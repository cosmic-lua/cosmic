--- What the windows of the desktop read of sites that the browser itself does not reach.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local HttpClient = require("cosmic.http")
local Json = require("cosmic.json")
local type Network = require("cmd.cosmic.tabos.network")
local type Page = require("cmd.cosmic.tabos.page")
local Poll = require("cosmic.poll")
local Sites = require("cmd.cosmic.tabos.sites")
local Url = require("cosmic.url")
local Ways = require("cmd.cosmic.tabos.ways")

local type Ask = {string: Json.Value}

--- What a window asks a site for, as `ask` says it.
local function asked(ask: Ask): (Sites.Ask) | (nil, Failure)
  local url, method, body, from, at = ask["url"], ask["method"], ask["body"], ask["from"], ask["at"]
  if not (url is string) then return nil, Failure.new("fetch takes a url") end
  local headers: mut {string: string} = {}
  for name, value in pairs(Json.object_of(ask["headers"]) or {}) do
    if value is string then headers[name] = value end
  end
  return { url = url, method = if method is string then method:upper() else "GET" end, headers = headers,
    body = if body is string then Codec.unbase64(body) else nil end, from = if from is string then from else "" end, page = ask["page"] == true, at = if at is string then at else nil end, lost = false }
end

local class Browsing
  page: Page.Page
  network: Network.Network
  keys: Home.Keys
  mut sites: Sites.Sites
  --- The answers that are read as they come, by number.
  streams: mut {integer: HttpClient.Response}
  mut streamed: integer

  --- The addresses to try for `typed`, which has no scheme ([`Ways.sites`]).
  function sites_of(self, typed: string): {string}
    local host = Ways.host(typed)
    local service = false
    for _, name in ipairs(self.network:services()) do
      if name == host or name:match("^[^.]+") == host then service = true end
    end
    -- What an exit node or the tunnel carries, and what is no one's but the public's: a name of the tailnet's or the tunnel's may have no https.
    local ways, _ = self.network:ways()
    local led = if ways ~= nil then ways.router:way(host) else nil end
    local public = led ~= nil and led.network ~= nil and not led.own and not Ways.own(host, self.keys:kept("secret.suffix"))
    return Ways.sites(typed, service, public)
  end

  --- Reads a site's answer as it comes, in events.
  function stream(self, ask: Ask): (Ask) | (nil, Failure)
    local ways, why = self.network:ways()
    if ways == nil then return nil, why end
    local wanted, bad = asked(ask)
    if wanted == nil then return nil, bad end
    local res, failed = self.sites:open(ways, wanted, HttpClient.FOREVER)
    if res == nil then return nil, failed end
    self.streamed = self.streamed + 1
    local number = self.streamed
    self.streams[number] = res
    Poll.spawn(function()
      while self.streams[number] == res do
        local piece, _ = res:read()
        if piece == nil or piece == false then break end
        self.page:event("piece", { stream = number, body = Codec.base64(piece) })
      end
      self.streams[number] = nil
      local _, _ = res:close()
      self.page:event("piece", { stream = number })
    end)
    return { status = res.status, type = res.headers["content-type"] or "", stream = number }
  end

  --- Forgets every site, as the next tailnet has its own.
  function anew(self)
    self.sites:clear()
    self.sites = Sites.open(self.keys, self.sites.ca)
  end
end

--- What it answers the page, by the request's name.
local DOES <const>: {string: function(self: Browsing, ask: Ask): (Ask) | (nil, Failure)} = {
  fetch = function(self, ask): (Ask) | (nil, Failure)
    local ways, why = self.network:ways()
    if ways == nil then return nil, why end
    local wanted, bad = asked(ask)
    if wanted == nil then return nil, bad end
    local urls = if wanted.url:find("^%w+://") ~= nil then { wanted.url } else self:sites_of(wanted.url) end
    local reply, body, final, cookies, site, led = self.sites:fetch(ways, wanted, urls)
    if reply == nil then return nil, body end
    local headers: mut {string: Json.Value} = {}
    for name, value in pairs(reply.headers) do
      if name ~= "set-cookie" then headers[name] = value end
    end
    return { status = reply.status, type = reply.headers["content-type"] or "", url = final, body = Codec.base64(body),
      headers = headers, cookies = cookies, site = site, from = led, leads = Sites.leads(reply, final) or "" }
  end,
  stream = function(self, ask): (Ask) | (nil, Failure)
    return self:stream(ask)
  end,
  unstream = function(self, ask): (Ask) | (nil, Failure)
    local number = ask["stream"]
    local res = if number is integer then self.streams[number] else nil end
    if number is integer and res ~= nil then
      self.streams[number] = nil
      local _, _ = res:close()
    end
    return {}
  end,
  cookie = function(self, ask): (Ask) | (nil, Failure)
    -- One that a site's own script wrote.
    local url, line = ask["url"], ask["line"]
    if not (url is string) or not (line is string) then
      return nil, Failure.new("cookie takes a url and a line")
    end
    local parts, bad = Url.parse(url)
    if parts == nil then return nil, bad end
    self.sites:take(parts, (line:gsub("[\r\n]", "")), true)
    return {}
  end,
}

local record Module
  type Browsing = Browsing
  DOES: {string: function(self: Browsing, ask: Ask): (Ask) | (nil, Failure)}
end

Module.DOES = DOES

--- What reads sites by `network`, trusting the certificates `ca`, or the usual ones for "".
function Module.new(page: Page.Page, network: Network.Network, keys: Home.Keys, ca: string): Browsing
  local browsing: Browsing = { page = page, network = network, keys = keys, sites = Sites.open(keys, ca), streams = {}, streamed = 0 }
  return browsing
end

return Module
