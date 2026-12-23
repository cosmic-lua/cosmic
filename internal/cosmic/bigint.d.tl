-- Arithmetic on non-negative integers at the Lua boundary, as the core
-- provides it. A number is a big-endian byte string, of any number of
-- leading zero bytes, "" being zero. A result has no leading zero byte,
-- and zero is one zero byte, except where a width is said. Every
-- function raises on an argument that is not a string or is longer than
-- its limit: `modulus_max` bytes for a modulus or an exponent,
-- `operand_max` for any other.
--- @kind binding

local type Failure = require("cosmic.failure")

local record bigint
  -- The most bytes of an operand that is neither a modulus nor an
  -- exponent.
  operand_max: integer
  -- The most bytes of a modulus or an exponent.
  modulus_max: integer

  -- base^exponent mod modulus. Raises on a modulus that is zero or
  -- even.
  powmod: function(base: string, exponent: string, modulus: string): string
  mul: function(a: string, b: string): string
  add: function(a: string, b: string): string
  -- a - b, or nil and a Failure (core/fail.h's cosmic_failure) when b
  -- is the larger.
  sub: function(a: string, b: string): (string) | (nil, Failure)
  -- a mod modulus. Raises on a zero modulus.
  mod: function(a: string, modulus: string): string
  -- -1, 0 or 1 as a is less than, equal to or greater than b.
  compare: function(a: string, b: string): integer

  -- The seven below take a time fixed by their arguments' lengths and by
  -- the modulus, and return at a fixed width. A modulus of zero raises.

  -- a mod modulus, in as many bytes as the modulus was given in.
  secret_mod: function(a: string, modulus: string): string
  -- (a + b) mod modulus, as wide as the modulus.
  secret_addmod: function(a: string, b: string, modulus: string): string
  -- (a - b) mod modulus, as wide as the modulus.
  secret_submod: function(a: string, b: string, modulus: string): string
  -- (a * b) mod modulus, as wide as the modulus. Raises on an even
  -- modulus.
  secret_mulmod: function(a: string, b: string, modulus: string): string
  -- base^exponent mod modulus, as wide as the modulus. Raises on an
  -- even modulus.
  secret_powmod: function(base: string, exponent: string, modulus: string): string
  -- a * b in #a + #b bytes.
  secret_mul: function(a: string, b: string): string
  -- a + b in one byte more than the longer of a and b.
  secret_add: function(a: string, b: string): string

  -- The three below are of Lua integers, not byte strings: the low 64
  -- bits of the result, as two's complement.
  wrapping_add: function(a: integer, b: integer): integer
  wrapping_sub: function(a: integer, b: integer): integer
  wrapping_mul: function(a: integer, b: integer): integer
end

return bigint
