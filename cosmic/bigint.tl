--- Arithmetic on non-negative integers of thousands of bits, for the protocols built on it: Diffie-Hellman, SRP, RSA
--- by hand.
---
--- A number is a big-endian byte string, as those protocols send and hash it. Leading zero bytes change nothing, and
--- "" is zero. A result is the shortest such string: no leading zero byte, and one zero byte for zero. [`Bigint.pad`]
--- gives the fixed width a protocol hashes. The functions for secrets return a string of fixed width themselves.
---
--- - [`Bigint.powmod`] is modular exponentiation.
--- - Four functions stand beside it in a protocol's formulas: they multiply, add, subtract ([`Bigint.sub`] refuses a
---   negative difference) and reduce.
--- - Seven more do that arithmetic for secrets, each in a time and at a width fixed by its arguments' lengths. Each
---   is named for the public function it stands beside: [`Bigint.secret_powmod`], [`Bigint.secret_mulmod`],
---   [`Bigint.secret_addmod`], [`Bigint.secret_submod`] and [`Bigint.secret_mod`] modulo a public number, plus
---   [`Bigint.secret_mul`] and [`Bigint.secret_add`] with no modulus. Each returns a [`Bigint.Secret`], which no
---   function that shows a value accepts. The checker refuses a secret passed to [`Bigint.mul`], and
---   [`Bigint.reveal`] marks where one leaves.
--- - [`Bigint.compare`] orders two numbers.
---
---     local shared = Bigint.powmod(their_public, my_secret, prime)
---
--- A number has a limit, so input from a peer cannot ask for unbounded work. A modulus or an exponent is at most
--- [`Bigint.modulus_bytes`] bytes (8192 bits). Any other operand is at most [`Bigint.operand_bytes`], twice that, so
--- the product of two numbers below a modulus can still be reduced. The limit counts the bytes given, leading zeros
--- included. A longer number raises, as does an argument that is neither a string nor a [`Bigint.Secret`]. Check the
--- length of what a peer sent before computing with it.
---
--- Secrets. The numbers are AWS-LC's (the bignum its RSA and ECC use), and two kinds of function hide a value.
---
--- [`Bigint.powmod`] hides its exponent. It calls the library's exponentiation for a secret exponent, which is
--- written to be constant in time and does the same work for every exponent of one string length. It walks every
--- 8-byte word the exponent's bytes fill, leading zero bytes included, so pass a secret exponent at the fixed width
--- its protocol gives it. A call with an exponent of no bytes returns at once. The library has no blinding to ask
--- for. Its modulus is public: the setup that depends on it divides. Its base is public too: it is reduced by a
--- division first. [`Bigint.secret_powmod`] is the exponentiation that hides its base and its result's size as well.
---
--- The seven functions for secrets hide the values of their operands, except the modulus. Each does the same work for
--- every operand of one string length, leading zero bytes counted, and returns a string whose length the arguments'
--- lengths fix. Neither the time nor the result's length reveals a value. Between reading the bytes and writing them,
--- they decide nothing by a value themselves. They call only Montgomery's multiplication (which the exponentiation is
--- built on) and operations the library documents as treating their operands as secret: bit-by-bit long division to
--- reduce an operand, addition and subtraction modulo the modulus, multiplication, addition and, for
--- [`Bigint.secret_powmod`], exponentiation for a secret exponent. This guarantee rests on the library's
--- documentation and code review, not on timing measurements, and nothing checks the compiled instructions. The
--- numbers they work in are wiped before they are freed. What still shows: the length of each argument, the modulus
--- (its byte length past leading zero bytes, its bit count, and whether it is even), and whether the call raised.
---
--- Nothing else is hidden. The four functions that stand beside [`Bigint.powmod`], and [`Bigint.compare`], take a
--- time that depends on their operands' values. The length of a shortest result shows how many leading zero bytes its
--- number had, and a secret's bytes are an ordinary string, which nothing wipes. Compare secrets with
--- [`cosmic.hash.equal`] over revealed strings of one width, not [`Bigint.compare`].
--- @computes

-- The raw module behind every function here lives under the reserved `internal.cosmic.` namespace. See
-- cosmic/store.tl for why it is off the public surface.
local raw = require("internal.cosmic.bigint")

local type Codec = require("cosmic.codec")
local String = require("cosmic.string")
local Failure = require("cosmic.failure")

--- A secret: a number that the functions for secrets return, held at
--- the fixed width each gives. Only those functions, and
--- [`Bigint.powmod`]'s exponent, take one, so a secret cannot reach a
--- function whose time shows its value without a [`Bigint.reveal`] that
--- says so. [`Bigint.hide`] makes one of bytes a protocol holds.
local class Secret
  --- Internal: returns the number's bytes, big-endian, at their width.
  --- Read them through [`Bigint.reveal`]. A function and not the bytes,
  --- because `print` and [`Json.encode_any`] show the fields of a table's
  --- values: neither shows or encodes a function.
  bytes: function(): Codec.Bytes

  --- Returns the secret's length and not its value, so a secret printed or logged by mistake shows nothing:
  --- `Bigint.Secret (32 bytes)`. A table that holds one is printed as its address, and is refused as JSON.
  function __tostring(self): string
    return "Bigint.Secret (" .. String.counted(#self.bytes(), "byte") .. ")"
  end
end

local record Bigint
  type Secret = Secret
  --- What a function for secrets takes as an operand, and
  --- [`Bigint.powmod`] as its exponent: a secret, or a public number as
  --- a string.
  type Number = Codec.Bytes | Secret

  --- The most bytes of a modulus or an exponent: 1024, which is 8192
  --- bits.
  modulus_bytes: integer
  --- The most bytes of an operand that is neither a modulus nor an
  --- exponent: 2048.
  operand_bytes: integer
end

Bigint.modulus_bytes = raw.modulus_max
Bigint.operand_bytes = raw.operand_max

--- Returns the bytes of `n`, a secret's or the string itself.
local function bytes(n: Bigint.Number): string
  if n is Secret then return n.bytes() end
  return n
end

--- Wraps `number`, a big-endian byte string a protocol holds secret (a private exponent, a password's hash), as a
--- [`Bigint.Secret`], keeping its width. Leading zero bytes count toward the time a function for secrets takes, so
--- pass `number` at the width its protocol gives it.
---
---     local exponent = Bigint.hide((assert(Rand.entropy(64))))
function Bigint.hide(number: Codec.Bytes): Bigint.Secret
  return { bytes = function(): string return number end }
end

--- Returns the bytes of `secret` at the width the function that made it gave. This is where a secret leaves the
--- functions for secrets, to be sent, hashed or compared with [`cosmic.hash.equal`]. What is done with them then may
--- show their value.
---
---     local sent = Bigint.reveal(Bigint.secret_powmod(generator, exponent, prime))
function Bigint.reveal(secret: Bigint.Secret): Codec.Bytes
  return secret.bytes()
end

--- Returns `base` to the power `exponent` modulo `modulus`. `modulus` must be odd, as every protocol prime and RSA
--- modulus is. Zero to the power zero is one, and everything modulo one is zero. The time taken hides the exponent's
--- value and nothing else (the module's doc says what shows). Raises on a zero or even modulus, and on a number over
--- its limit.
---
--- The exponent may be a [`Bigint.Secret`]. The result is public, as a protocol sends it.
---
---     local public = Bigint.powmod(generator, secret, prime)
function Bigint.powmod(base: Codec.Bytes, exponent: Bigint.Number, modulus: Codec.Bytes): Codec.Bytes
  return raw.powmod(base, bytes(exponent), modulus)
end

--- Returns the product of `a` and `b`.
function Bigint.mul(a: Codec.Bytes, b: Codec.Bytes): Codec.Bytes
  return raw.mul(a, b)
end

--- Returns the sum of `a` and `b`.
function Bigint.add(a: Codec.Bytes, b: Codec.Bytes): Codec.Bytes
  return raw.add(a, b)
end

--- Returns `a` minus `b`, or nil and a [`Failure`] when `b` is larger. A byte string is never negative, and the
--- difference does not wrap. To subtract modulo `m`, add `m` to `a` first, or use [`Bigint.secret_submod`].
---
---     local difference = assert(Bigint.sub(Bigint.add(a, m), Bigint.mod(b, m)))
function Bigint.sub(a: Codec.Bytes, b: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  return raw.sub(a, b)
end

--- Returns the remainder of `a` modulo `modulus`, from zero to `modulus` less one. Raises on a zero modulus.
function Bigint.mod(a: Codec.Bytes, modulus: Codec.Bytes): Codec.Bytes
  return raw.mod(a, modulus)
end

--- Returns `base` to the power `exponent` modulo an odd `modulus`, for a secret base and exponent. The result has the
--- same length as `modulus`, padded with zero bytes on the left. It matches [`Bigint.powmod`], and zero to the power
--- zero is one. The time taken depends on the lengths of `base` and `exponent` and on the modulus, not on their
--- values. Pass a secret exponent at the fixed width its protocol gives it. Its length counts in whole 8-byte words.
--- The base may be up to [`Bigint.operand_bytes`], and the exponent up to [`Bigint.modulus_bytes`]. Raises on a zero
--- or even modulus, and on a number over its limit.
---
---     local shared = Bigint.secret_powmod(their_public, my_secret, prime)
function Bigint.secret_powmod(base: Bigint.Number, exponent: Bigint.Number, modulus: Codec.Bytes): Bigint.Secret
  return Bigint.hide(raw.secret_powmod(bytes(base), bytes(exponent), modulus))
end

--- Returns the remainder of `a` modulo `modulus`, for a secret `a`. The result has the same length as `modulus`,
--- padded with zero bytes on the left. The time taken depends on the length of `a` and on the modulus, not on the
--- value of `a` (the module's doc says what shows). It takes longer than
--- [`Bigint.mod`]: a step for each stretch of `a` nearly as long as the
--- modulus, or, modulo an even number or a short one, a step for each
--- bit of `a`. Raises on a zero modulus and on a number over its limit.
---
---     local digit = Bigint.secret_mod(hashed, order)
function Bigint.secret_mod(a: Bigint.Number, modulus: Codec.Bytes): Bigint.Secret
  return Bigint.hide(raw.secret_mod(bytes(a), modulus))
end

--- Returns `a` plus `b` modulo `modulus`, for secret operands, in as many bytes as `modulus` has. Either operand may
--- be any number within its limit, including at or above the modulus. The time taken depends on the lengths of `a`
--- and `b` and on the modulus, not on their values. Raises on a zero modulus and on a number over its limit.
function Bigint.secret_addmod(a: Bigint.Number, b: Bigint.Number, modulus: Codec.Bytes): Bigint.Secret
  return Bigint.hide(raw.secret_addmod(bytes(a), bytes(b), modulus))
end

--- Returns `a` minus `b` modulo `modulus`, for secret operands, in as many bytes as `modulus` has. When `b` is
--- larger, `modulus` is added back, so nothing is refused. The operand limits, timing and raises match
--- [`Bigint.secret_addmod`].
---
---     local base = Bigint.secret_submod(their_public, masked, prime)
function Bigint.secret_submod(a: Bigint.Number, b: Bigint.Number, modulus: Codec.Bytes): Bigint.Secret
  return Bigint.hide(raw.secret_submod(bytes(a), bytes(b), modulus))
end

--- Returns `a` times `b` modulo an odd `modulus`, for secret operands, in as many bytes as `modulus` has. The operand
--- limits and timing match [`Bigint.secret_addmod`]. Raises on a zero or even modulus, and on a number over its
--- limit.
---
---     local masked = Bigint.secret_mulmod(multiplier, verifier, prime)
function Bigint.secret_mulmod(a: Bigint.Number, b: Bigint.Number, modulus: Codec.Bytes): Bigint.Secret
  return Bigint.hide(raw.secret_mulmod(bytes(a), bytes(b), modulus))
end

--- Returns `a` times `b` for secret operands, with no modulus. The result has `#a + #b` bytes, padded with zero bytes
--- on the left. The time taken depends on the two lengths, not on the values, so pass each secret at the fixed width
--- its protocol gives it. The product of two long operands is longer than [`Bigint.operand_bytes`], and no function
--- here accepts it. Raises on a number over its limit.
function Bigint.secret_mul(a: Bigint.Number, b: Bigint.Number): Bigint.Secret
  return Bigint.hide(raw.secret_mul(bytes(a), bytes(b)))
end

--- Returns `a` plus `b` for secret operands, with no modulus. The result is one byte longer than the longer of `a`
--- and `b`, which always holds the sum. The time taken depends on the two lengths, not on the values. Raises on a
--- number over its limit.
---
---     local exponent = Bigint.secret_add(a, Bigint.secret_mul(u, x))
function Bigint.secret_add(a: Bigint.Number, b: Bigint.Number): Bigint.Secret
  return Bigint.hide(raw.secret_add(bytes(a), bytes(b)))
end

--- Returns -1, 0 or 1 as `a` is less than, equal to or greater than `b` as numbers. Leading zero bytes do not count.
function Bigint.compare(a: Codec.Bytes, b: Codec.Bytes): integer
  return raw.compare(a, b)
end

--- Returns `number` in `width` bytes, padded with zero bytes on the left, as a protocol hashes or sends it. Returns
--- nil and a [`Failure`] when the number needs more bytes than `width`. Zero fits in a width of 0 as "". Raises on a
--- negative width. This function enforces no size limit: it accepts a string of any length and returns `width` bytes
--- however large. Pass only a caller-chosen `width`, never a peer's.
---
---     local sent = assert(Bigint.pad(public, #prime))
function Bigint.pad(number: Codec.Bytes, width: integer): (Codec.Bytes) | (nil, Failure)
  if width < 0 then error("bigint: pad's width must be 0 or more", 2) end
  local first = number:find("[^\0]")
  local digits = if first == nil then "" else number:sub(first) end
  if #digits > width then
    return nil, Failure.new("bigint: the number needs " .. String.counted(#digits, "byte") .. ", more than " .. tostring(width))
  end
  return string.rep("\0", width - #digits) .. digits
end

return Bigint
