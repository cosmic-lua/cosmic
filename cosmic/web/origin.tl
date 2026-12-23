--- Origins as [`cosmic.web.csrf`] and [`cosmic.web.cors`] compare them: the
--- `scheme://host[:port]` a browser sends in its Origin header, and the one a
--- `Referer` or the request itself names, each reduced to one spelling so
--- that two names of one origin are equal and nothing else is.
--- @public

local Json = require("cosmic.json")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Origin
  --- What a list of origins [`Origin.set`] reads may hold besides them.
  record SetOptions
    --- Takes "null", the origin of a sandboxed frame or a file.
    null?: boolean
    --- Takes "*", any origin, kept in the set as "*".
    any?: boolean
    --- The frames between the caller of [`Origin.set`] and the code it
    --- blames for a bad entry: 1, the default, blames its caller's caller.
    level?: integer
  end
end

local DEFAULT_PORT <const>: {string:string} = { http = "80", https = "443" }

--- The longest origin read: a browser's is far shorter.
local MAX_LENGTH <const> = 300

--- `scheme://authority` reduced to one spelling, or nil: an http or https
--- scheme, a host of labels of letters, digits, dashes and underscores
--- (docker-compose names have them) joined by dots, with one more dot at the end allowed, none empty or starting or
--- ending in a dash (or a bracketed IP literal), an optional port from 1 to 65535, in lowercase, the scheme's
--- default port dropped.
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

--- `text` as an origin in one spelling: it must be exactly an origin, with
--- no userinfo, path, query or fragment. Nil for anything else, for "null"
--- and for a value a client repeated (the server joins repeated headers with
--- ", ").
--- @param text string An Origin header, or an origin an app lists
--- @return string | nil The origin, "http://example.com:8080"
function Origin.normalize(text: string): string?
  if #text > MAX_LENGTH then return nil end
  local scheme, authority = text:match("^(%a[%w+.-]*)://([^/?#@%s,]*)$")
  if scheme == nil or authority == nil then return nil end
  return reduce(scheme, authority)
end

--- The origins an app lists, `list`, as a set in [`Origin.normalize`]'s
--- spelling, with "null" and "*" where `opts` takes them. Raises,
--- with `what` ("cors: allow_origins") naming the option, for an entry that
--- is no origin, not a string, or a "null" or "*" `opts` does not take.
---
---     local set = Origin.set({ "HTTPS://App.example.com:443" }, "allow_origins")
---     assert(set["https://app.example.com"] == true)
--- @param list {string} | nil The origins, nil for none
--- @param what string The option's name, for a refusal
--- @param opts SetOptions | nil What it takes besides origins
--- @return {string:boolean} The set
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

--- The origin of the URL `text`, which may have a path, a query and a
--- fragment (a `Referer`); nil where it names none, or carries userinfo.
--- @param text string The URL
--- @return string | nil The origin, in [`Origin.normalize`]'s spelling
function Origin.of_url(text: string): string?
  if #text > 8192 then return nil end
  local scheme, authority = text:match("^(%a[%w+.-]*)://([^/?#]*)")
  if scheme == nil or authority == nil or authority:find("[@%s,]") ~= nil then return nil end
  return reduce(scheme, authority)
end

--- The origin the request was made to: its scheme and `Host` (or the
--- proxy's, with `trusted_proxy`). Nil where the request named no host.
--- @param req Types.Request The request
--- @return string | nil The origin
function Origin.of_request(req: Types.Request): string?
  local host = req.host
  if host == nil then return nil end
  return reduce(req.scheme, host)
end

return Origin
