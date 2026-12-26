--- The connections of the terminal's programs that go by the tab's node, each by a number that the page knows it by.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
local type Net = require("cosmic.net")
local type Network = require("cmd.cosmic.tabos.network")
local type Page = require("cmd.cosmic.tabos.page")
local Poll = require("cosmic.poll")
local Tls = require("cosmic.tls")

local type Ask = {string: Json.Value}

local WAIT <const> = Clock.seconds(20)

local class Connections
  page: Page.Page
  network: Network.Network
  --- Certificates to trust besides the public ones, "" for none.
  ca: string
  --- What is open, by number.
  conns: mut {integer: Net.Conn}
  --- What waits for a call from the tailnet for a program, by the number that its connection will have.
  listeners: mut {integer: Net.Acceptor}
  mut dialed: integer

  --- Dials a machine of the tailnet for a program: the connection's number. What it sends arrives in events.
  --- With `tls` the node speaks TLS to the machine, and the program does not. It goes the way that [`cmd.cosmic.tabos.network`] says for
  --- `agent` and `git`, or nowhere: the browser's own way is https alone, and the page takes that.
  function dial(self, host: string, port: integer, tls: boolean, agent: boolean, git: boolean): (Ask) | (nil, Failure)
    local led, lost = self.network:way(host, agent, git)
    if led == nil then return nil, lost end
    if led == "browser" then
      return nil, Failure.new(("%s:%d: a web page reaches the public by https alone"):format(host, port))
    end
    local ways, why = self.network:ways()
    if ways == nil then return nil, why end
    if tls then host = ways:full(host) end
    local conn, why2 = ways.router:dial(host, port, WAIT)
    if conn == nil then return nil, why2 end
    if tls then
      local client, why3 = Tls.client({ classical = true, ca = if self.ca ~= "" then self.ca else nil end })
      if client == nil then return nil, why3 end
      local secured, why4 = conn:start_tls(client, host)
      if secured == nil then
        local _, _ = conn:close()
        return nil, why4
      end
    end
    self.dialed = self.dialed + 1
    local number = self.dialed
    self:holds(number, conn)
    return { conn = number }
  end

  --- Keeps `conn` for a program, by `number`. What it sends arrives in events.
  --- Whoever calls this answers with the number before it waits for anything: the page drops what comes before that.
  function holds(self, number: integer, conn: Net.Conn)
    self.conns[number] = conn
    Poll.spawn(function()
      while self.conns[number] == conn do
        local data, why3 = conn:read()
        if data == nil then
          self.page:event("conn", { conn = number, why = why3.message })
          break
        end
        if data == false then
          self.page:event("conn", { conn = number })
          break
        end
        self.page:event("conn", { conn = number, body = Codec.base64(data) })
      end
    end)
  end

  --- Listens on `port` of this machine of the tailnet: the number of the connection that [`called`] makes of it.
  function listen(self, port: integer): (Ask) | (nil, Failure)
    local node, why = self.network:online()
    if node == nil then return nil, why end
    local listener, why2 = node:listen(port)
    if listener == nil then return nil, why2 end
    self.dialed = self.dialed + 1
    self.listeners[self.dialed] = listener
    return { conn = self.dialed }
  end

  --- Has the connection `number` be that of the first machine that calls, and listens no more.
  function called(self, number: integer): (Ask) | (nil, Failure)
    local listener = self.listeners[number]
    if listener == nil then return nil, Failure.new("nothing listens") end
    local conn, why = listener:accept()
    local waited = self.listeners[number] == listener
    self.listeners[number] = nil
    if waited then local _, _ = listener:close() end
    if conn == nil then return nil, why end
    if not waited then
      local _, _ = conn:close()
      return nil, Failure.new("it is closed")
    end
    self:holds(number, conn)
    return {}
  end

  --- Writes `body` to a program's connection, or closes it where there is none.
  function send_on(self, number: integer, body?: string): (Ask) | (nil, Failure)
    local listener = self.listeners[number]
    if listener ~= nil and body == nil then
      self.listeners[number] = nil
      local _, _ = listener:close()
    end
    local conn = self.conns[number]
    if conn == nil then return {} end
    if body == nil then
      self.conns[number] = nil
      local _, _ = conn:close()
      return {}
    end
    local ok, why = conn:write(body)
    if ok == nil then return nil, why end
    return {}
  end
end

local record Module
  type Connections = Connections
  --- What it answers the page, by the request's name.
  DOES: {string: function(self: Connections, ask: Ask): (Ask) | (nil, Failure)}
end

Module.DOES = {
  dial = function(self, ask): (Ask) | (nil, Failure)
    local host, port = ask["host"], ask["port"]
    if not (host is string) or not (port is integer) then
      return nil, Failure.new("dial takes a host and a port")
    end
    return self:dial(host, port, ask["tls"] == true, ask["agent"] == true, ask["git"] == true)
  end,
  listen = function(self, ask): (Ask) | (nil, Failure)
    local port = ask["port"]
    if not (port is integer) then return nil, Failure.new("listen takes a port") end
    return self:listen(port)
  end,
  called = function(self, ask): (Ask) | (nil, Failure)
    local number = ask["conn"]
    if not (number is integer) then return nil, Failure.new("called takes a connection") end
    return self:called(number)
  end,
  send = function(self, ask): (Ask) | (nil, Failure)
    local number, body = ask["conn"], ask["body"]
    if not (number is integer) then return nil, Failure.new("send takes a connection") end
    return self:send_on(number, if body is string then Codec.unbase64(body) else nil end)
  end,
}

--- The connections by `network`, none yet.
function Module.new(page: Page.Page, network: Network.Network, ca: string): Connections
  local connections: Connections = { page = page, network = network, ca = ca, conns = {}, listeners = {}, dialed = 0 }
  return connections
end

return Module
