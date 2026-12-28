--- Shared HTTP/2 definitions beneath the frame codec, used by the client in [`cosmic.http.h2`] and the server in
--- [`cosmic.http.server`]. Provides RFC 9113 constants other than frame types and flags, error code names, safe
--- formatting of peer bytes in failures, and header list rules (RFC 9113 8.2).
--- @computes

local Fields = require("cosmic.http.fields")
local Hpack = require("cosmic.http.hpack")

local record h2_rules
  --- SETTINGS_HEADER_TABLE_SIZE.
  HEADER_TABLE_SIZE: integer
  --- SETTINGS_ENABLE_PUSH.
  ENABLE_PUSH: integer
  --- SETTINGS_MAX_CONCURRENT_STREAMS.
  MAX_CONCURRENT_STREAMS: integer
  --- SETTINGS_INITIAL_WINDOW_SIZE.
  INITIAL_WINDOW_SIZE: integer
  --- SETTINGS_MAX_FRAME_SIZE.
  MAX_FRAME_SIZE: integer
  --- SETTINGS_MAX_HEADER_LIST_SIZE.
  MAX_HEADER_LIST_SIZE: integer

  --- The window every stream and connection starts with.
  START_WINDOW: integer
  --- The frame size every peer starts with.
  START_FRAME_SIZE: integer
  --- The largest frame size a peer may ask for.
  MOST_FRAME_SIZE: integer
  --- The largest window.
  MOST_WINDOW: integer
  --- The largest stream identifier.
  MOST_STREAM: integer
  --- The bytes of a frame's head.
  HEAD_BYTES: integer

  --- The fields only HTTP/1.1 has: refused in a request, malformed in a
  --- response (RFC 9113 8.2.2).
  CONNECTION_FIELDS: {string: boolean}
end

h2_rules.HEADER_TABLE_SIZE = 0x1
h2_rules.ENABLE_PUSH = 0x2
h2_rules.MAX_CONCURRENT_STREAMS = 0x3
h2_rules.INITIAL_WINDOW_SIZE = 0x4
h2_rules.MAX_FRAME_SIZE = 0x5
h2_rules.MAX_HEADER_LIST_SIZE = 0x6

h2_rules.START_WINDOW = 65535
h2_rules.START_FRAME_SIZE = 16384
h2_rules.MOST_FRAME_SIZE = 16777215
h2_rules.MOST_WINDOW = 0x7fffffff
h2_rules.MOST_STREAM = 0x7fffffff
h2_rules.HEAD_BYTES = 9

h2_rules.CONNECTION_FIELDS = {
  connection = true, ["keep-alive"] = true, ["proxy-connection"] = true, ["transfer-encoding"] = true,
  upgrade = true,
}

--- RFC 9113's error codes by name, from 0 up.
local ERROR_LIST <const> = {
  "NO_ERROR", "PROTOCOL_ERROR", "INTERNAL_ERROR", "FLOW_CONTROL_ERROR", "SETTINGS_TIMEOUT", "STREAM_CLOSED",
  "FRAME_SIZE_ERROR", "REFUSED_STREAM", "CANCEL", "COMPRESSION_ERROR", "CONNECT_ERROR", "ENHANCE_YOUR_CALM",
  "INADEQUATE_SECURITY", "HTTP_1_1_REQUIRED",
}
local ERROR_NAMES <const>: mut {integer: string} = {}
for i, name in ipairs(ERROR_LIST) do
  ERROR_NAMES[i - 1] = name
end

--- Returns the name of an error code, or its number when RFC 9113 does not define one.
function h2_rules.error_name(code: integer): string
  return ERROR_NAMES[code] or ("error 0x%x"):format(code)
end

local SHOWN_MOST <const> = 200

--- Returns `text` formatted safely for a failure message, cut to SHOWN_MOST bytes. Escapes control bytes, bytes past
--- ASCII (including UTF-8 C1 controls and bidi overrides) and backslashes as `\xHH` so none moves a terminal, starts
--- a forged log line or reads as an escape.
function h2_rules.shown(text: string): string
  local cut = text:sub(1, SHOWN_MOST)
  local escaped = cut:gsub("[%c\\\128-\255]", function(c: string): string
    return ("\\x%02x"):format(c:byte()!)
  end)
  if #text > SHOWN_MOST then escaped = escaped .. "..." end
  return escaped
end

--- Returns the fields from `from` on as a map by name, plus a map of repeated names to their value lists. Repeated
--- values are joined with [`Fields.join`].
---
--- Returns nil and a reason if a field is malformed (RFC 9113 8.2): a pseudo-header, a name that is not a token or
--- has an uppercase letter, a value with a control byte (including CR, LF and NUL), or a field only HTTP/1.1 has.
--- `message` names the list ("a response" or "a request"), and `pseudo` gives the reason when a pseudo-header
--- appears.
function h2_rules.field_map(fields: {Hpack.Field}, from: integer, message: string, pseudo: string):
    (mut {string: string}, {string: {string}}) | (nil, string)
  local out: mut {string: string} = {}
  -- Join a repeated name's values after reading all fields; joining on each field would take quadratic time.
  local repeated: mut {string: mut {string}} = {}
  for i = from, #fields do
    local field = fields[i]!
    local name, value = field.name, field.value
    if name:sub(1, 1) == ":" then return nil, pseudo end
    if not Fields.token(name) then
      return nil, "a field's name, " .. h2_rules.shown(name) .. ", is not a token"
    end
    if name:find("[A-Z]") then return nil, "a field's name holds an uppercase letter" end
    -- Go's transport refuses the same bytes (httpguts.ValidHeaderFieldValue).
    if Fields.controls(value) then
      return nil, "field " .. name .. "'s value holds a control byte"
    end
    if h2_rules.CONNECTION_FIELDS[name] == true then
      return nil, message .. " holds " .. name .. ", which HTTP/2 does not send"
    end
    local was = out[name]
    if was == nil then
      out[name] = value
    else
      local list = repeated[name] or { was }
      list[#list + 1] = value
      repeated[name] = list
    end
  end
  for name, list in pairs(repeated) do
    out[name] = Fields.join(name, list)
  end
  return out, repeated
end

return h2_rules
