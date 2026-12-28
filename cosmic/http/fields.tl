--- The pieces of HTTP field grammar (RFC 9110 section 5.6) that the
--- server, its wire reader, the HTTP/2 client, multipart, MCP and the web
--- framework all read:
--- a token, optional whitespace, parameters, a media type and a weight. Each is written once here,
--- so a fix to one is made once, and each runs in time linear in its
--- text, whatever a client sends. It requires only the core's text
--- bindings, which test a token and a value's bytes in C.
---
---     local Fields = require("cosmic.http.fields")
---     assert(Fields.token("gzip") and not Fields.token("a b"))
---     assert(Fields.trim(" \tvalue \t") == "value")
---     assert(Fields.qvalue("0.5") == 500)
--- @public
--- @computes

local Failure = require("cosmic.failure")
local raw = require("internal.cosmic.text")

local record Fields
  --- A Lua pattern for one token, unanchored, to build longer patterns
  --- with: `("^(" .. Fields.TOKEN .. ")/(" .. Fields.TOKEN .. ")$")`.
  TOKEN: string

  --- A header map as a reply or a response holds it: each name in the
  --- case it was written, to one line or a list of lines.
  type Headers = {string: string | {string}}

  --- How [`Fields.params`] reads a list of parameters.
  record ParamsOptions
    --- Undoes a quoted string's backslash escapes (RFC 9110 5.6.4). A
    --- browser writes a multipart name's or filename's `\` as it is,
    --- so a Content-Disposition is read without.
    escapes?: boolean
    --- Refuses a parameter it cannot read, a quote not closed and a name
    --- given twice, where a lenient read stops or keeps the last.
    strict?: boolean
  end

  --- A media type read by [`Fields.media_type`].
  record MediaType
    --- The lowercase `type/subtype`; "" where none was given.
    essence: string
    --- The parameters by lowercase name, a quoted value unquoted.
    params: {string:string}
  end
end

Fields.TOKEN = "[%w!#$%%&'*+.^_`|~-]+"

--- The values of a field `name` (lowercase) given more than once, as one
--- value: a list (", "), but cookie pairs with "; " (RFC 6265 5.4, RFC
--- 9113 8.2.3).
function Fields.join(name: string, values: {string}): string
  return table.concat(values, if name == "cookie" then "; " else ", " end)
end

--- Has `headers`, a response's, hold the lines of a repeated Set-Cookie
--- with "\n" between: a cookie may hold a ", " of its own. `repeated` has
--- the values of each name given more than once.
function Fields.part_cookies(headers: mut {string:string}, repeated: {string:{string}})
  local cookies = repeated["set-cookie"]
  if cookies ~= nil then headers["set-cookie"] = table.concat(cookies, "\n") end
end

--- The size a Content-Length of one value names: nil where it is not
--- digits alone or names more than 18 digits past its leading zeros.
function Fields.length(text: string): integer?
  if not text:find("^%d+$") then return nil end
  local digits = text:gsub("^0+", "")
  if digits == "" then return 0 end
  if #digits > 18 then return nil end
  return math.tointeger(tonumber(digits))
end

--- [`Fields.length`] for a reader that holds a body to a limit:
--- `math.maxinteger`, over every limit, where the digits are more than
--- it takes; nil only where they are not digits alone.
function Fields.length_or_most(text: string): integer?
  local size = Fields.length(text)
  if size == nil and text:find("^%d+$") ~= nil then return math.maxinteger end
  return size
end

--- Every byte a URL never holds literally, to its escape: a space, a
--- control byte, a byte past ASCII, and `"` `<` `>` `\` `^` `` ` `` `{`
--- `|` `}` -- the bytes Python requests' requote_uri escapes. Every
--- reserved byte and `%` are left out: what they mean is the caller's.
local escape_unsafe: mut {string:string} = {}
do
  for byte = 0, 255 do
    local ch = string.char(byte)
    if byte <= 32 or byte >= 127 or ('"<>\\^`{|}'):find(ch, 1, true) ~= nil then
      escape_unsafe[ch] = ("%%%02X"):format(byte)
    end
  end
end

--- `tail`, what follows a URL's scheme and authority, as a request sends
--- it: each `%` not followed by two hex digits is written `%25`, and each
--- byte `escape_unsafe` holds is escaped.
---
---     assert(Fields.escaped("/caf\xc3\xa9?q=100%") == "/caf%C3%A9?q=100%25")
function Fields.escaped(tail: string): string
  local percents = tail:gsub("()%%", function(percent: integer): string
    return if tail:find("^%x%x", percent + 1) then "%" else "%25" end
  end)
  return (percents:gsub('[\0-\32\127-\255"<>\\^`{|}]', escape_unsafe))
end

--- Whether `text` is a token (RFC 9110 5.6.2): a method, a header's name,
--- a coding. False for anything that is not a string.
function Fields.token(text: any): boolean
  return text is string and raw.http_token(text)
end

--- Whether `text` holds a byte no header value holds: a control byte
--- other than a tab (CR, LF and NUL among them), or DEL.
function Fields.controls(text: string): boolean
  return raw.http_controls(text)
end

--- True, or nil and why the header line `name: value` cannot be written:
--- a name that is no token (an empty one, one holding a space, a `:`, CR,
--- LF or NUL), or a value holding a byte [`Fields.controls`] finds, which
--- could end the line early and smuggle in another. A list is checked
--- value by value. The one rule of what cosmic sends: the client's
--- requests, the server's replies and cosmic.http.message's.
---
---     assert(Fields.sendable("X-Id", "a b"))
---     assert(not Fields.sendable("X-Id", "a\r\nX-Evil: 1"))
function Fields.sendable(name: string, value: string | {string}): (true) | (nil, Failure)
  if not Fields.token(name) then
    return nil, Failure.new(("header %q: its name is not a token"):format(name))
  end
  if value is string then
    if not Fields.controls(value) then return true end
    value = { value }
  end
  for _, entry in ipairs(value) do
    if Fields.controls(entry) then
      return nil, Failure.new(("header %s: its value holds a control byte"):format(name))
    end
  end
  return true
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

--- The comma-separated members of a header's value, trimmed, the
--- empty ones dropped.
---
---     assert(#Fields.members("gzip, , br") == 2)
function Fields.members(value: string): {string}
  if not value:find(",", 1, true) then
    local bare = Fields.trim(value)
    return if bare == "" then {} else { bare } end
  end
  local out: mut {string} = {}
  for member in value:gmatch("[^,]+") do
    local bare = Fields.trim(member)
    if bare ~= "" then out[#out + 1] = bare end
  end
  return out
end

--- Whether the comma-separated `value` lists `token` (lowercase), in any
--- case; false for a header not sent (nil).
---
---     assert(Fields.lists("Keep-Alive, Upgrade", "upgrade"))
function Fields.lists(value: string?, token: string): boolean
  for _, member in ipairs(Fields.members(value or "")) do
    if member:lower() == token then return true end
  end
  return false
end

local SEMICOLON <const> = 59
local QUOTE <const> = 34
--- A parameter's name and the `=` after it, with the OWS around it.
local PARAM_NAME <const> = "^(" .. Fields.TOKEN .. ")[ \t]*=[ \t]*"

--- The value of a parameter at `pos` of `text` and where it ends: a
--- quoted string (its escapes undone where `escapes`), or what runs to
--- the next `;`, trimmed; and whether a quote it opened was closed (an
--- open quote's value runs to the text's end).
local function param_value(text: string, pos: integer, escapes: boolean): string, integer, boolean
  local n = #text
  if text:byte(pos) ~= QUOTE then
    local semicolon = text:find(";", pos, true) or (n + 1)
    return Fields.trim(text, pos, semicolon - 1), semicolon, true
  end
  local parts: mut {string} = {}
  local at = pos + 1
  while at <= n do
    local stop_at = text:find(if escapes then '["\\]' else '"' end, at)
    if stop_at == nil then break end
    parts[#parts + 1] = text:sub(at, stop_at - 1)
    if text:byte(stop_at) == QUOTE then return table.concat(parts), stop_at + 1, true end
    parts[#parts + 1] = text:sub(stop_at + 1, stop_at + 1)
    at = stop_at + 2
  end
  parts[#parts + 1] = text:sub(at)
  return table.concat(parts), n + 1, false
end

--- The parameters `;name=value` of `text` from `from` (1 when nil), by
--- lowercase name: a media type's (`text/html; charset=utf-8`), a
--- Content-Disposition's, an Accept range's. A value is a token, or a
--- quoted string (RFC 9110 5.6.6) whose backslash escapes are undone
--- where `opts.escapes` (a browser writes a multipart filename's `\` as
--- it is). OWS may stand around each `;` and `=`; an unquoted value runs
--- to the next `;`, trimmed.
---
--- Lenient by default, as a reader of what any client sends: it skips a
--- parameter it cannot read (`;level`, `;;`) to the next `;`, and a name
--- given twice keeps its last value. Where `opts.strict`, it returns
--- nil and why for either, and for a quote not closed. Time is linear in
--- the text's length.
---
---     local params = assert(Fields.params('text/html; Charset="utf-8"', 10))
---     assert(params["charset"] == "utf-8")
function Fields.params(text: string, from?: integer, opts?: Fields.ParamsOptions): ({string:string}) | (nil, Failure)
  local strict = opts ~= nil and opts.strict == true
  local escapes = opts ~= nil and opts.escapes == true
  local params: mut {string:string} = {}
  local pos = from or 1
  local n = #text
  while true do
    while ows(text:byte(pos)) do pos = pos + 1 end
    if pos > n then return params end
    local last, name: integer?, string? = nil, nil
    if text:byte(pos) == SEMICOLON then
      local after = pos + 1
      while ows(text:byte(after)) do after = after + 1 end
      local _, ends, found = text:find(PARAM_NAME, after)
      last, name = ends, found
    end
    if last == nil or name == nil then
      if strict then return nil, Failure.new("a parameter is malformed") end
      -- Lenient: skip to the next `;`, so a later parameter (an Accept range's q=0) is still read.
      local skip = text:find(";", pos + 1, true)
      if skip == nil then return params end
      pos = skip
    else
      local value, ends, closed = param_value(text, last + 1, escapes)
      if strict and not closed then return nil, Failure.new("a quote is not closed") end
      pos = ends
      local key = name:lower()
      if strict and params[key] ~= nil then
        return nil, Failure.new("it names " .. key .. " twice")
      end
      params[key] = value
    end
  end
end

--- The media type `text` writes (a Content-Type's value, or one range of
--- an Accept header): its essence and its parameters, read leniently as
--- [`Fields.params`] reads them, a quoted string's escapes undone. A
--- header not sent (nil) has the essence "" and no parameters. The
--- essence runs to the first `;`: one with a space in it
--- (`text/html charset=utf-8`) is no type that a reader takes.
---
---     local media = Fields.media_type("Text/HTML; charset=UTF-8")
---     assert(media.essence == "text/html" and media.params["charset"] == "UTF-8")
function Fields.media_type(text?: string): Fields.MediaType
  if text == nil then return { essence = "", params = {} } end
  local semicolon = text:find(";", 1, true)
  -- Lenient: a header no parameter of which can be read still names its type.
  local params = assert(Fields.params(text, semicolon or (#text + 1), { escapes = true }))
  return { essence = (Fields.trim(text, 1, semicolon and (semicolon - 1)):lower()), params = params }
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

--- The names under which `headers` holds the header `name`, in any case,
--- sorted: none, one, or more where two spellings were set.
function Fields.names(headers: Fields.Headers, name: string): {string}
  local want = name:lower()
  local names: mut {string} = {}
  for key in pairs(headers) do
    if key:lower() == want then names[#names + 1] = key end
  end
  table.sort(names)
  return names
end

--- Every line of the header `name` of `headers`, in any case, joined as
--- [`Fields.join`] joins them; "" where there is none.
function Fields.joined(headers: Fields.Headers, name: string): string
  local parts: mut {string} = {}
  for _, key in ipairs(Fields.names(headers, name)) do
    local value = headers[key]
    if value is string then
      parts[#parts + 1] = value
    elseif value ~= nil then
      for _, entry in ipairs(value) do
        parts[#parts + 1] = entry
      end
    end
  end
  return Fields.join(name:lower(), parts)
end

--- Adds the field names of `value` ("Accept-Encoding, Cookie") to the
--- Vary of `headers`, in place, as one line: a name it lists already, in
--- any case, is not added again, and `*` stands alone, taking in every
--- other name. Every Vary line, in any spelling, is read and folded into
--- one under the first name, or "Vary". The one Vary merge of the server
--- and the web layer.
---
---     local headers: mut {string: string | {string}} = { vary = "cookie" }
---     Fields.vary(headers, "Accept-Encoding, Cookie")
---     assert(headers["vary"] == "cookie, Accept-Encoding")
function Fields.vary(headers: mut {string: string | {string}}, value: string)
  local had: mut {string:boolean} = {}
  local list: mut {string} = {}
  for token in Fields.joined(headers, "vary"):gmatch("[^,%s]+") do
    local lower = token:lower()
    if lower == "*" then return end
    if had[lower] ~= true then
      had[lower] = true
      list[#list + 1] = token
    end
  end
  local before = #list
  for token in value:gmatch("[^,%s]+") do
    local lower = token:lower()
    if lower == "*" then
      list, before = { "*" }, 0
      break
    end
    if had[lower] ~= true then
      had[lower] = true
      list[#list + 1] = token
    end
  end
  if #list == before then return end
  local names = Fields.names(headers, "vary")
  for _, key in ipairs(names) do
    headers[key] = nil
  end
  headers[names[1] or "Vary"] = table.concat(list, ", ")
end

return Fields
