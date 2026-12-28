--- Origins as [`cosmic.web.csrf`] and [`cosmic.web.cors`] compare them. Normalizes the `scheme://host[:port]` from an
--- Origin header, a `Referer`, or the request itself into one spelling so equivalent origins are equal and nothing
--- else is.
--- @public

local Json = require("cosmic.json")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Origin
  --- Options controlling what extra values [`Origin.set`] accepts besides origins.
  record SetOptions
    --- Accepts "null", the origin of a sandboxed frame or a file.
    null?: boolean
    --- Accepts "*", for any origin, kept in the set as "*".
    any?: boolean
    --- Stack frames between the caller of [`Origin.set`] and the code blamed for a bad entry. Defaults to 1, which
    --- blames the caller's caller.
    level?: integer
  end
end

local DEFAULT_PORT <const>: {string:string} = { http = "80", https = "443" }

--- The longest origin read: a browser's is far shorter.
local MAX_LENGTH <const> = 300

--- Normalizes `scheme://authority` to one spelling in lowercase with the default port dropped, or returns nil.
--- Requires an http or https scheme and an optional port from 1 to 65535. The host must be a bracketed IP literal or
--- dot-separated labels of letters, digits, dashes, and underscores (used in docker-compose names), with one trailing
--- dot allowed and no label empty or starting or ending in a dash.
local function reduce(scheme: string, authority: string): string?
  scheme = scheme:lower()
  if DEFAULT_PORT[scheme] == nil then return nil end
  local host, port = authority:match("^(%[[%x:.]+%])(:%d+)$")
  if host == nil then host = authority:match("^(%[[%x:.]+%])$") end
  if host == nil then
    host, port = authority:match("^([%w._-]+)(:%d+)$")
    if host == nil then host = authority:match("^([%w._-]+)$") end
  end
  if host == nil or host == "" then return nil end
  if host:sub(1, 1) ~= "[" then
    -- One dot may end a name (`example.com.`): the root's, which a browser keeps in the origin.
    for label in (host:gsub("(.)%.$", "%1") .. "."):gmatch("([^.]*)%.") do
      if label == "" or label:find("^%-") ~= nil or label:find("%-$") ~= nil then return nil end
    end
  end
  local number: integer? = nil
  if port ~= nil then
    number = math.tointeger(tonumber(port:sub(2)))
    if number == nil or number < 1 or number > 65535 or #port > 6 then return nil end
    if tostring(number) == DEFAULT_PORT[scheme] then number = nil end
  end
  return Url.origin(scheme, host:lower(), number)
end

--- Normalizes `text` (an Origin header or an origin an app lists) to one spelling, such as "http://example.com:8080".
--- `text` must be an origin alone, with no userinfo, path, query, or fragment. Returns nil for anything else, for
--- "null", and for a repeated header value (the server joins repeated headers with ", ").
function Origin.normalize(text: string): string?
  if #text > MAX_LENGTH then return nil end
  local scheme, authority = text:match("^(%a[%w+.-]*)://([^/?#@%s,]*)$")
  if scheme == nil or authority == nil then return nil end
  return reduce(scheme, authority)
end

--- Converts `list` into a set of origins in [`Origin.normalize`]'s spelling, including "null" and "*" when `opts`
--- accepts them. Raises with `what` (such as "cors: allow_origins") if an entry is not a string, not a valid origin,
--- or a "null" or "*" that `opts` does not accept.
---
---     local set = Origin.set({ "HTTPS://App.example.com:443" }, "allow_origins")
---     assert(set["https://app.example.com"] == true)
function Origin.set(list: {string}?, what: string, opts?: Origin.SetOptions): mut {string:boolean}
  local take_any = opts ~= nil and opts.any == true
  local take_null = opts ~= nil and opts.null == true
  local level = if opts ~= nil and opts.level ~= nil then opts.level else 1 end
  local also = if take_any and take_null then ', "null" or "*"'
    elseif take_null then ' or "null"' elseif take_any then ' or "*"' else "" end
  local set: mut {string:boolean} = {}
  for _, each in ipairs(list or {}) do
    if (take_any and each == "*") or (take_null and each == "null") then
      set[each] = true
    else
      local normal = if each is string then Origin.normalize(each) else nil end
      if normal == nil then
        error(("%s: %s is not an http or https origin like https://app.example.com (no path)%s"):format(
          what, Json.quote(tostring(each)), also), 2 + level)
      end
      set[normal] = true
    end
  end
  return set
end

--- Returns the origin of the URL `text` in [`Origin.normalize`]'s spelling, or nil if `text` has no valid origin or
--- carries userinfo. `text` may include a path, query, and fragment (such as a `Referer`).
function Origin.of_url(text: string): string?
  if #text > 8192 then return nil end
  local scheme, authority = text:match("^(%a[%w+.-]*)://([^/?#]*)")
  if scheme == nil or authority == nil or authority:find("[@%s,]") ~= nil then return nil end
  return reduce(scheme, authority)
end

--- Returns the origin the request was made to, using its scheme and `Host` (or the proxy's with `trusted_proxy`).
--- Returns nil if the request names no host.
function Origin.of_request(req: Types.Request): string?
  local host = req.host
  if host == nil then return nil end
  return reduce(req.scheme, host)
end

return Origin
