--- Byte-to-text encodings: hexadecimal and base64 (RFC 4648), run in the core. Decoders are strict and total. They
--- return nil and a [`Failure`] for any text that no encoder here would write (a character outside the alphabet, a
--- bad length, misplaced padding, or nonzero trailing bits), rather than guessing. Every string a decoder accepts
--- encodes back to itself, except for hex digit case and the line breaks that [`Codec.unbase64_lines`] skips.
---
--- - [`Codec.hex`] and [`Codec.unhex`]: lower-case hex, the way to show a digest or a key. The decoder reads either
---   case.
--- - [`Codec.base64`] and [`Codec.unbase64`]: the standard alphabet, padded, for data in text formats and headers.
--- - [`Codec.unbase64_lines`]: the same, broken into lines, as an email attachment (MIME, RFC 2045) or a PEM block
---   carries it.
--- - [`Codec.base64url`] and [`Codec.unbase64url`]: the URL- and filename-safe alphabet, unpadded, for tokens and
---   file names.
---
--- Every function takes and returns a whole string. The `cosmic codec` verb streams the same encodings for input too
--- large for a single string.
---
---     local text = Codec.base64("hello")      -- "aGVsbG8="
---     local bytes = assert(Codec.unbase64(text))
--- @computes

local Failure = require("cosmic.failure")
local raw = require("internal.cosmic.text")

local record Codec
  --- A string that holds bytes rather than text, such as a digest, a key, or a sealed message. It is an alias for
  --- `string`, so the checker accepts either in place of the other. It tells a reader to encode the value with
  --- [`Codec.hex`] or [`Codec.base64`] before putting it in text, and tells a language with its own byte type to use
  --- that type. A parameter of this type also accepts text, treated as its raw bytes.
  type Bytes = string
end

--- Returns the byte at `index` of `text`, raising at the caller if `index` is out of range (like
--- [`cosmic.string.byte_at`], with its own message). Defined here rather than required because the test harness
--- reaches this module (through [`cosmic.hash`]), and editing a module it reaches moves every verdict's key
--- (internal/build/harness_epoch.tl's `library`).
local function byte_at(text: string, index: integer): integer
  local byte = if index >= 1 then text:byte(index) else nil end
  if byte == nil then
    error(("codec: byte %d is outside the text (1 to %d)"):format(index, #text), 2)
  end
  return byte
end

--- What a function returns for a failure of this module: nil and a
--- Failure of `why` under the module's name.
local refuse <const> = Failure.refuser("codec")

--- Returns `s` as lowercase hexadecimal, two digits per byte.
function Codec.hex(s: Codec.Bytes): string
  return raw.hex(s)
end

--- Decodes hexadecimal text in either case to bytes. Returns nil and a Failure if `s` has an odd number of digits or
--- a character that is not a hex digit.
function Codec.unhex(s: string): (Codec.Bytes) | (nil, Failure)
  local bytes, at = raw.unhex(s)
  if bytes ~= nil then
    return bytes
  end
  if at == 0 then
    return refuse(("hex text of odd length %d"):format(#s))
  end
  return refuse(("byte 0x%02x at %d is not a hex digit"):format(byte_at(s, at), at))
end

--- Decodes base64 text `s` using the core. Uses the URL-safe alphabet when `url` is true, and the standard alphabet
--- otherwise. `padded` says whether `s` must carry `=` padding to a multiple of four characters or none. `lines`
--- skips CR and LF first. `name` labels the encoding in a refusal.
local function decode(s: string, url_safe: boolean, padded: boolean, lines: boolean,
                      name: string): (string) | (nil, Failure)
  local bytes, at, kind = raw.unbase64(s, url_safe, padded, lines)
  if bytes ~= nil then return bytes end
  local length = if lines then "length %d without its line breaks" else "length %d" end
  if kind == "length" then
    return refuse(("%s text of " .. length .. ", not a multiple of 4"):format(name, at))
  elseif kind == "over" then
    return refuse(("%s text of " .. length .. " leaves one character over"):format(name, at))
  elseif kind == "padding" then
    return refuse(("%s text has misplaced '=' padding at %d"):format(name, at))
  elseif kind == "byte" then
    return refuse(("byte 0x%02x at %d is outside the %s alphabet"):format(byte_at(s, at), at, name))
  end
  return refuse(("%s text ends in nonzero padding bits"):format(name))
end

--- Encodes `s` as base64 in the standard alphabet (`A-Z a-z 0-9 + /`), `=`-padded to a multiple of four characters,
--- with no line breaks.
function Codec.base64(s: Codec.Bytes): string
  return raw.base64(s, false, true)
end

--- Decodes standard, padded base64 text `s`. Returns nil and a Failure on any of:
---
--- - a length that is not a multiple of four
--- - a character outside the alphabet (whitespace and line breaks included)
--- - `=` anywhere outside the last one or two places
--- - a last character whose unused bits are not zero
function Codec.unbase64(s: string): (Codec.Bytes) | (nil, Failure)
  return decode(s, false, true, false, "base64")
end

--- Decodes standard, padded base64 text `s` broken into lines, as MIME (RFC 2045) writes an email attachment and PEM
--- writes a key. Skips every CR and LF, and checks the rest as strictly as [`Codec.unbase64`]. Any other whitespace
--- fails.
function Codec.unbase64_lines(s: string): (Codec.Bytes) | (nil, Failure)
  return decode(s, false, true, true, "base64")
end

--- Encodes `s` as base64url in the URL- and filename-safe alphabet (`-` and `_` in place of `+` and `/`), without `=`
--- padding, as JSON Web Tokens use.
function Codec.base64url(s: Codec.Bytes): string
  return raw.base64(s, true, false)
end

--- Decodes unpadded base64url text `s`. It is as strict as [`Codec.unbase64`], but it refuses `=` padding. Returns
--- nil and a Failure on any of:
---
--- - a length that leaves one character over
--- - a character outside the alphabet
--- - a last character whose unused bits are not zero
function Codec.unbase64url(s: string): (Codec.Bytes) | (nil, Failure)
  return decode(s, true, false, false, "base64url")
end

return Codec
