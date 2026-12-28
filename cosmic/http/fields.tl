--- HTTP field grammar parsers (RFC 9110 section 5.6) shared by the server, wire reader, HTTP/2 client, multipart,
--- MCP, and web framework: tokens, optional whitespace, parameters, media types, and weights. Each parser runs in
--- linear time regardless of input. The module depends only on the core text bindings, which check token and value
--- bytes in C.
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

  --- Header map for a reply or response: each name keeps its original case and maps to a single value or a list of
  --- values.
  type Headers = {string: string | {string}}

  --- How [`Fields.params`] reads a list of parameters.
  record ParamsOptions
    --- Unescapes backslashes in quoted strings (RFC 9110 5.6.4). Browsers send `\` literally in multipart name and
    --- filename values, so Content-Disposition is read without this option.
    escapes?: boolean
    --- Rejects unreadable parameters, unclosed quotes, and duplicate names. Without it, parsing stops on errors or
    --- keeps the last duplicate.
    strict?: boolean
  end

  --- A media type read by [`Fields.media_type`].
  record MediaType
    --- The lowercase `type/subtype`; "" where none was given.
    essence: string
    --- Parameters keyed by lowercase name, with quoted values unquoted.
    params: {string:string}
  end
end

Fields.TOKEN = "[%w!#$%%&'*+.^_`|~-]+"

--- Joins repeated values for lowercase header `name` into one value: "; " for cookie and ", " for all other headers
--- (RFC 6265 5.4, RFC 9113 8.2.3).
function Fields.join(name: string, values: {string}): string
  return table.concat(values, if name == "cookie" then "; " else ", " end)
end

--- Joins repeated Set-Cookie values in `headers` with "\n" because a cookie value can contain ", ". `repeated` holds
--- the values for each repeated header name.
function Fields.part_cookies(headers: mut {string:string}, repeated: {string:{string}})
  local cookies = repeated["set-cookie"]
  if cookies ~= nil then headers["set-cookie"] = table.concat(cookies, "\n") end
end

--- Parses a single Content-Length value. Returns nil if `text` is not all digits or has more than 18 digits after
--- leading zeros.
function Fields.length(text: string): integer?
  if not text:find("^%d+$") then return nil end
  local digits = text:gsub("^0+", "")
  if digits == "" then return 0 end
  if #digits > 18 then return nil end
  return math.tointeger(tonumber(digits))
end

--- Like [`Fields.length`], for readers that cap body size. Returns `math.maxinteger` when `text` is all digits but
--- exceeds the digit limit, and nil only when `text` is not all digits.
function Fields.length_or_most(text: string): integer?
  local size = Fields.length(text)
  if size == nil and text:find("^%d+$") ~= nil then return math.maxinteger end
  return size
end

--- Maps bytes that cannot appear literally in a URL to their percent-escapes: space, control bytes, non-ASCII bytes,
--- and `"` `<` `>` `\` `^` `` ` `` `{` `|` `}` (matching Python requests' requote_uri). Reserved bytes and `%` are
--- left untouched because their meaning belongs to the caller.
local escape_unsafe: mut {string:string} = {}
do
  for byte = 0, 255 do
    local ch = string.char(byte)
    if byte <= 32 or byte >= 127 or ('"<>\\^`{|}'):find(ch, 1, true) ~= nil then
      escape_unsafe[ch] = ("%%%02X"):format(byte)
    end
  end
end

--- Escapes `tail` (the part of a URL after scheme and authority) for a request. Rewrites any `%` not followed by two
--- hex digits as `%25`, and escapes every byte in `escape_unsafe`.
---
---     assert(Fields.escaped("/caf\xc3\xa9?q=100%") == "/caf%C3%A9?q=100%25")
function Fields.escaped(tail: string): string
  local percents = tail:gsub("()%%", function(percent: integer): string
    return if tail:find("^%x%x", percent + 1) then "%" else "%25" end
  end)
  return (percents:gsub('[\0-\32\127-\255"<>\\^`{|}]', escape_unsafe))
end

--- Reports whether `text` is an HTTP token (RFC 9110 5.6.2), such as a method, header name, or coding. Returns false
--- for non-strings.
function Fields.token(text: any): boolean
  return text is string and raw.http_token(text)
end

--- Reports whether `text` contains a byte forbidden in header values: any control byte other than tab (including CR,
--- LF, and NUL), or DEL.
function Fields.controls(text: string): boolean
  return raw.http_controls(text)
end

--- Checks whether the header `name: value` is safe to send, returning true or nil and a failure. Rejects non-token
--- names (empty, or containing space, `:`, CR, LF, or NUL) and values with bytes flagged by [`Fields.controls`],
--- which could split the line and inject another header. Checks a list value by value. This rule applies to all
--- headers cosmic sends: client requests, server replies, and cosmic.http.message.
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

--- Reports whether byte `b` is space or tab (RFC 9110 OWS). Returns false for nil (past the end of the string).
function Fields.ows(b: integer?): boolean
  return b == 32 or b == 9
end

local ows <const> = Fields.ows

--- Returns `text` from `from` (default 1) to `to` (default the end of `text`, clamped to its length) with leading and
--- trailing spaces and tabs removed. Scans one byte at a time because `^[ \t]*(.-)[ \t]*$` backtracks quadratically
--- on inner runs of spaces and tabs.
function Fields.trim(text: string, from?: integer, to?: integer): string
  local first, last = from or 1, math.min(to or #text, #text)
  while first <= last and ows(text:byte(first)) do first = first + 1 end
  while last >= first and ows(text:byte(last)) do last = last - 1 end
  return text:sub(first, last)
end

--- Returns the trimmed comma-separated members of `value`, dropping empty ones.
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

--- Returns whether the comma-separated `value` lists `token` (lowercase), ignoring case. Returns false when the
--- header was not sent (nil).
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

--- Returns the parameter value at `pos` in `text`, the index where it ends, and whether an opening quote was closed.
--- A quoted value has its escapes undone when `escapes` is true; an unclosed quote runs to the end of `text`. An
--- unquoted value runs to the next `;`, trimmed.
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

--- Returns the `;name=value` parameters of `text` starting at `from` (1 when nil), keyed by lowercase name. This
--- covers media types (`text/html; charset=utf-8`), Content-Disposition, and Accept ranges. A value is a token or a
--- quoted string (RFC 9110 5.6.6). When `opts.escapes` is true, backslash escapes in quoted strings are undone
--- (browsers send `\` literally in multipart filenames). OWS may appear around `;` and `=`, and an unquoted value
--- runs to the next `;`, trimmed.
---
--- Parsing is lenient by default for client input: malformed parameters (`;level`, `;;`) are skipped to the next `;`,
--- and duplicate names keep their last value. When `opts.strict` is true, malformed parameters, duplicate names, and
--- unclosed quotes return nil and a failure. Runs in linear time in the length of `text`.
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

--- Parses a media type from `text` (a Content-Type value or one range of an Accept header) into its essence and
--- parameters. Parameters are parsed leniently with [`Fields.params`] and quoted-string escapes undone. A nil `text`
--- (header not sent) gives essence "" and no parameters. The essence runs to the first `;`, so a value with a space
--- (`text/html charset=utf-8`) does not match any valid media type.
---
---     local media = Fields.media_type("Text/HTML; charset=UTF-8")
---     assert(media.essence == "text/html" and media.params["charset"] == "UTF-8")
function Fields.media_type(text?: string): Fields.MediaType
  if text == nil then return { essence = "", params = {} } end
  local semicolon = text:find(";", 1, true)
  -- Lenient: a header with unreadable parameters still yields its type.
  local params = assert(Fields.params(text, semicolon or (#text + 1), { escapes = true }))
  return { essence = (Fields.trim(text, 1, semicolon and (semicolon - 1)):lower()), params = params }
end

--- Returns the qvalue in `text` (RFC 9110 12.4.2: `0` to `1`, at most three decimal places) in thousandths, or nil if
--- invalid.
function Fields.qvalue(text: string): integer?
  if text == "0" or text == "0." then return 0 end
  if text == "1" or text:find("^1%.0?0?0?$") ~= nil then return 1000 end
  local decimals = text:match("^0%.(%d%d?%d?)$")
  if decimals == nil then return nil end
  return math.tointeger(tonumber((decimals .. "00"):sub(1, 3)))
end

--- Returns the sorted keys in `headers` that match `name`, ignoring case. May be empty, or have more than one entry
--- if multiple casings were set.
function Fields.names(headers: Fields.Headers, name: string): {string}
  local want = name:lower()
  local names: mut {string} = {}
  for key in pairs(headers) do
    if key:lower() == want then names[#names + 1] = key end
  end
  table.sort(names)
  return names
end

--- Returns all values of header `name` in `headers`, ignoring case, joined as in [`Fields.join`], or "" if absent.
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

--- Adds the field names in `value` ("Accept-Encoding, Cookie") to the Vary header of `headers` in place as one line.
--- Names already present (ignoring case) are not duplicated, and `*` stands alone, absorbing all other names. All
--- existing Vary headers in any casing are folded into one under the first existing key, or "Vary". Shared by the
--- server and the web layer.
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
