--- The pieces of HTTP field grammar (RFC 9110 section 5.6) that the
--- server, its wire reader, multipart and the web framework all read:
--- a token, optional whitespace and a weight. Each is written once here,
--- so a fix to one is made once, and each runs in time linear in its
--- text, whatever a client sends. It requires nothing.
---
---     local Fields = require("cosmic.http.fields")
---     assert(Fields.token("gzip") and not Fields.token("a b"))
---     assert(Fields.trim(" \tvalue \t") == "value")
---     assert(Fields.qvalue("0.5") == 500)
--- @public

local record Fields
  --- A Lua pattern for one token, unanchored, to build longer patterns
  --- with: `("^(" .. Fields.TOKEN .. ")/(" .. Fields.TOKEN .. ")$")`.
  TOKEN: string
end

Fields.TOKEN = "[%w!#$%%&'*+.^_`|~-]+"

local WHOLE_TOKEN <const> = "^" .. Fields.TOKEN .. "$"

--- Whether `text` is a token (RFC 9110 5.6.2): a method, a header's name,
--- a coding. False for anything that is not a string.
function Fields.token(text: any): boolean
  return text is string and text:find(WHOLE_TOKEN) ~= nil
end

--- Whether byte `b` is a space or a tab, RFC 9110's OWS; nil, past the
--- text's end, is not.
function Fields.ows(b: integer?): boolean
  return b == 32 or b == 9
end

local ows <const> = Fields.ows

--- `text` from `from` (1 when nil) to `to` (its end when nil or past it), without
--- the spaces and tabs at either end. Scanned a byte at a time: a
--- pattern's `^[ \t]*(.-)[ \t]*$` would retry at every position of an
--- inner run of them, in time that grows with the square of the run.
function Fields.trim(text: string, from?: integer, to?: integer): string
  local first, last = from or 1, math.min(to or #text, #text)
  while first <= last and ows(text:byte(first)) do first = first + 1 end
  while last >= first and ows(text:byte(last)) do last = last - 1 end
  return text:sub(first, last)
end

--- The qvalue `text` writes (RFC 9110 12.4.2: `0` to `1`, three decimals
--- at most), in thousandths, or nil where it is none.
function Fields.qvalue(text: string): integer?
  if text == "0" or text == "0." then return 0 end
  if text == "1" or text:find("^1%.0?0?0?$") ~= nil then return 1000 end
  local decimals = text:match("^0%.(%d%d?%d?)$")
  if decimals == nil then return nil end
  return math.tointeger(tonumber((decimals .. "00"):sub(1, 3)))
end

return Fields
