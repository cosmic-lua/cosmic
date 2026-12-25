--- The sites of the tailnet and of the WireGuard tunnel, as the tab's windows ask for them: what a browser says of a request
--- (where it comes from, and its cookies), said by the node, since no page may reach the node itself.

local Clock = require("cosmic.clock")
local Cookies = require("cosmic.web.cookies")
local Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local type Net = require("cosmic.net")
local type Tunnels = require("cmd.cosmic.tabos.tunnel")
local Url = require("cosmic.url")

local WAIT <const> = Clock.seconds(20)
local MOST <const> = 24 * 1024 * 1024
local REDIRECTS <const> = 8
--- How many cookies one site may keep, and how long one may be.
local COOKIES_MOST <const> = 60
local COOKIE_MOST <const> = 4096

--- One request of a window.
local record Ask
  url: string
  method: string
  headers: {string: string}
  body: string?
  --- Where it comes from: the origin of the page that asks, "" for none (what is typed), or "agent" for an agent or a page of the
  --- desktop's own. That one is led to no other site: each is let go by the person, so the page looks at where it leads.
  from: string
  --- Whether it asks for a page to show, and not for a part of the one that asks. A part comes from its own site alone.
  page: boolean
  --- Whether it comes from its own site, whichever name `url` has for that: a redirect leads to no other.
  own: boolean
  --- The page that asks for a part, whose cookies the answer brings.
  at: string?
  --- Whether nothing listened where it asked last.
  mut lost: boolean
end

local record Cookie
  name: string
  value: string
  path: string
  secure: boolean
  --- Hidden from the site's own scripts.
  hidden: boolean
  strict: boolean
  --- When it ends, in nanoseconds since 1970; 0 for one that ends with the tab.
  ends: integer
end

--- What a page's script may not say of its own request, as the Fetch standard lists it.
local OWN <const>: {string: boolean} = {
  ["accept-charset"] = true, ["accept-encoding"] = true, ["connection"] = true, ["content-length"] = true, ["cookie"] = true,
  ["date"] = true, ["dnt"] = true, ["expect"] = true, ["host"] = true, ["keep-alive"] = true, ["origin"] = true, ["referer"] = true,
  ["set-cookie"] = true, ["te"] = true, ["trailer"] = true, ["transfer-encoding"] = true, ["upgrade"] = true, ["via"] = true,
}

--- Whether a browser reads `host` as the node does: a name of plain letters, or an address in its usual form. A browser
--- takes `1681915909` and `0x64.5` for addresses, which the node would look up as names of machines.
local function plain(host: string): boolean
  if host:find("^%[[%x:.]+%]$") ~= nil or host:find("^[%x:]*:[%x:.]*$") ~= nil then return true end
  if host:find("^[%w._-]+$") == nil then return false end
  local last = host:match("([^.]*)%.?$") or ""
  if last:find("^%d+$") == nil and last:lower():find("^0x%x*$") == nil then return true end
  local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  for _, part in ipairs({ a or "x", b or "x", c or "x", d or "x" }) do
    local n = math.tointeger(tonumber(part))
    if n == nil or n > 255 or tostring(n) ~= part then return false end
  end
  return true
end

--- The origin of `parts` as a browser writes it, with no port where it is the scheme's own.
local function origin_of(parts: Url.Parts): string
  local usual = if parts.scheme == "https" then 443 else 80 end
  return Url.origin(parts.scheme, parts.host:lower(), if parts.port ~= usual then parts.port else nil end)
end

--- `url` with the whole name of the machine or Service it names by its first label, which is the name in its certificate.
local function whole(ways: Tunnels.Ways, url: string): (Url.Parts, string) | (nil, Failure)
  local parts, bad = Url.parse(url)
  if parts == nil then return nil, bad end
  if parts.scheme ~= "http" and parts.scheme ~= "https" then
    return nil, Failure.new("only http and https sites open here: " .. url)
  end
  if not plain(parts.host) then
    return nil, Failure.new("not a name of a machine: " .. parts.host)
  end
  local suffix = ways:suffix()
  if parts.scheme == "https" and suffix ~= "" and parts.host:find("[.:]") == nil and ways:lookup(parts.host) ~= nil then
    local rest = url:match("^%w+://[^/?#]*(.*)$") or ""
    local port = if parts.port ~= nil and parts.port ~= 443 then ":" .. tostring(parts.port) else "" end
    local given = parts.userinfo
    local user = if given ~= nil then given .. "@" else "" end
    local full = "https://" .. user .. parts.host:lower() .. "." .. suffix .. port .. rest
    local again, bad2 = Url.parse(full)
    if again == nil then return nil, bad2 end
    return again, full
  end
  return parts, url
end

--- Where `res`, which `url` answered, leads.
local function leads(res: Http.Response, url: string): string?
  local to = res.headers["location"]
  return if to ~= nil and res.status >= 300 and res.status <= 399 then Url.resolve(url, to) else nil end
end

local class Sites
  keys: Home.Keys
  --- The cookies of each host. A port has none of its own, as in every browser.
  mut jar: mut {string: mut {Cookie}}
  --- Certificates the tab trusts besides the public ones: a test's.
  ca: string

  --- The cookies that a visit before this one left.
  function load(self)
    local kept, _ = self.keys:read("cookies")
    local held = if kept is string then Json.decode_object(kept) else nil end
    if held == nil then return end
    for host, list in pairs(held) do
      local cookies: mut {Cookie} = {}
      for _, one in ipairs(Json.array_of(list) or {}) do
        local c = Json.object_of(one) or {}
        local name, value, path, ends = c["name"], c["value"], c["path"], c["ends"]
        if name is string and value is string and path is string and ends is integer then
          cookies[#cookies + 1] = { name = name, value = value, path = path, ends = ends, secure = c["secure"] == true,
            hidden = c["hidden"] == true, strict = c["strict"] == true }
        end
      end
      self.jar[host] = cookies
    end
  end

  --- Drops every cookie: the next network may be another's, with the same names and addresses.
  function clear(self)
    self.jar = {}
    self:keep()
  end

  --- Keeps those that last longer than the tab.
  function keep(self)
    local out: mut {string: Json.Value} = {}
    local now = Clock.now_ns()
    for host, list in pairs(self.jar) do
      local lasting: mut {Json.Value} = {}
      for _, c in ipairs(list) do
        if c.ends > now then
          lasting[#lasting + 1] = { name = c.name, value = c.value, path = c.path, ends = c.ends, secure = c.secure, hidden = c.hidden, strict = c.strict }
        end
      end
      if #lasting > 0 then out[host] = Json.array(lasting) end
    end
    local text = Json.encode(out)
    if text ~= nil then local _, _ = self.keys:write("cookies", text) end
  end

  --- Takes the `Set-Cookie` lines `lines` of `parts`'s site, or one that its script wrote.
  function take(self, parts: Url.Parts, lines: string, script: boolean)
    local host, now, lasting = parts.host:lower(), Clock.now_ns(), false
    for line in lines:gmatch("[^\n]+") do
      if #line > COOKIE_MOST or utf8.len(line) == nil then continue end
      local set, _ = Cookies.parse_set_cookie(line)
      if set == nil or (script and set.http_only) or (set.secure and parts.scheme ~= "https") then
        continue
      end
      -- One for a whole domain would reach the other sites of the tailnet: the tab gives it to its own site alone.
      if (set.name:find("^__Host%-") or set.name:find("^__Secure%-")) and not set.secure then
        continue
      end
      local age, until_ns = set.max_age_seconds, set.expires_ns
      local ends = if age ~= nil then now + (math.max(-1, math.min(age, 34560000)) * 1000000000) elseif until_ns ~= nil then math.max(1, until_ns) else 0 end
      local kept: mut {Cookie} = {}
      local path = set.path or "/"
      local refused = false
      for _, c in ipairs(self.jar[host] or {}) do
        if c.name == set.name and c.path == path then
          if script and c.hidden then refused = true else continue end
        end
        if c.ends == 0 or c.ends > now then kept[#kept + 1] = c end
      end
      if not refused and (ends == 0 or ends > now) then
        kept[#kept + 1] = { name = set.name, value = set.value, path = path, secure = set.secure, hidden = set.http_only,
          strict = set.same_site == "Strict", ends = ends }
      end
      while #kept > COOKIES_MOST do table.remove(kept, 1) end
      self.jar[host] = kept
      lasting = true
    end
    if lasting then self:keep() end
  end

  --- The cookies for a request to `parts`, "" for none; `outside` where another site's page led there.
  function cookies(self, parts: Url.Parts, outside: boolean, script: boolean): string
    local found: mut {string} = {}
    local now, path = Clock.now_ns(), if parts.path == "" then "/" else parts.path end
    for _, c in ipairs(self.jar[parts.host:lower()] or {}) do
      local under = path == c.path or (path:sub(1, #c.path) == c.path and (c.path:sub(-1) == "/" or path:sub(#c.path + 1, #c.path + 1) == "/"))
      if under and (c.ends == 0 or c.ends > now) and (parts.scheme == "https" or not c.secure) and not (outside and c.strict) and
          not (script and c.hidden) then
        found[#found + 1] = if c.name == "" then c.value else c.name .. "=" .. c.value end
      end
    end
    return table.concat(found, "; ")
  end

  --- Opens `ask`, following its redirects: the response, whose body is still to read, where it was found, and what
  --- site led there last.
  function open(self, ways: Tunnels.Ways, ask: Ask, wait: integer, at?: string): (Http.Response, string, Url.Parts, string) | (nil, Failure)
    local url, method, body, from = at or ask.url, ask.method, ask.body, ask.from
    if method == "TRACE" or method == "TRACK" or method == "CONNECT" then
      return nil, Failure.new("no page may send " .. method)
    end
    for _ = 0, REDIRECTS do
      local parts, full = whole(ways, url)
      if parts == nil then return nil, full end
      url = full
      local site = origin_of(parts)
      if ask.own and from == "" then from = site end
      local same = from == "" or from == site
      -- Before anything is sent: a page's scripts reach their own site alone, and so does a form.
      if not same and (not ask.page or (method ~= "GET" and method ~= "HEAD")) then
        return nil, Failure.new("another site: " .. site)
      end
      local headers: mut {string: string} = {}
      for name, value in pairs(ask.headers) do
        local lower = name:lower()
        if not (OWN[lower] == true) and lower:find("^sec%-") == nil and lower:find("^proxy%-") == nil then
          headers[lower] = value
        end
      end
      headers["sec-fetch-site"] = if from == "" then "none" elseif same then "same-origin" else "cross-site" end
      headers["sec-fetch-mode"] = if ask.page then "navigate" else "cors" end
      headers["sec-fetch-dest"] = if ask.page then "document" else "empty" end
      if method ~= "GET" and method ~= "HEAD" then headers["origin"] = site end
      local cookies = self:cookies(parts, not same, false)
      if cookies ~= "" then headers["cookie"] = cookies end
      local res, failed = Http.open(url, { method = method, timeout_ns = wait, follow = false, headers = headers, body = body,
        -- A tailnet's certificates come from Let's Encrypt, whose servers offer no hybrid key exchange; WireGuard is around it.
        classical = true, ca = if self.ca ~= "" then self.ca else nil end, low_speed_bytes = if wait == Http.FOREVER then 0 else nil end,
        dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
          -- So it is too where the request's own time ends first.
          ask.lost = true
          local conn, why = ways:dial(host, port, { timeout_ns = WAIT })
          ask.lost = conn == nil
          if conn == nil then return nil, why end
          return conn
        end })
      if res == nil then return nil, failed end
      local set = res.headers["set-cookie"]
      if set ~= nil then self:take(parts, set, false) end
      local to = leads(res, url)
      if to == nil then return res, url, parts, from end
      if from == "agent" then
        local next_parts, bad = whole(ways, to)
        if next_parts == nil then
          local _, _ = res:close()
          return nil, bad
        end
        if origin_of(next_parts) ~= site then return res, url, parts, from end
      end
      local _, _ = res:close()
      if res.status == 303 or (method == "POST" and (res.status == 301 or res.status == 302)) then
        if method ~= "HEAD" then method, body = "GET", nil end
      end
      -- What another site led to stays led by another site.
      if from ~= "" and from ~= "agent" and not same then from = "null" end
      url = to
    end
    return nil, Failure.new("too many redirects")
  end

  --- All of what `ask` asks for, at the first of `urls` where something listens.
  function fetch(self, ways: Tunnels.Ways, ask: Ask, urls: {string}): (Http.Response, string, string, string, string, string) | (nil, Failure)
    local res, url, parts, from = self:open(ways, ask, WAIT, urls[1])
    local other = urls[2]
    -- What else fails, such as a certificate, is not a reason to go on without TLS.
    if res == nil and other ~= nil and ask.lost then
      local first = url
      res, url, parts, from = self:open(ways, ask, WAIT, other)
      if res == nil and ask.lost then return nil, first end
    end
    if res == nil then return nil, url end
    local pieces: mut {string} = {}
    local size = 0
    while true do
      local piece, why = res:read()
      if piece == nil then
        local _, _ = res:close()
        return nil, why
      end
      if piece == false then break end
      size = size + #piece
      if size > MOST then
        local _, _ = res:close()
        return nil, Failure.new("more than 24 MB")
      end
      pieces[#pieces + 1] = piece
    end
    local _, _ = res:close()
    -- A page's scripts see the cookies of the page, not those of the part that it asked for.
    local shown = if ask.at ~= nil then Url.parse(ask.at) else nil end
    if shown == nil or origin_of(shown) ~= origin_of(parts!) then shown = parts! end
    return res, table.concat(pieces), url, self:cookies(shown, false, true), origin_of(parts!), from!
  end
end

local record Kept
  type Ask = Ask
  type Sites = Sites
end

--- Where `res`, which `url` answered, leads.
function Kept.leads(res: Http.Response, url: string): string?
  return leads(res, url)
end

--- The sites, with the cookies that `keys` holds.
function Kept.open(keys: Home.Keys, ca: string): Sites
  local sites: Sites = { keys = keys, jar = {}, ca = ca }
  sites:load()
  return sites
end

return Kept
