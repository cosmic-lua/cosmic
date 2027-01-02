--- Services of this computer, offered on its tailnet: each connection to a port goes to the socket of one service
--- ([`Service.run`]), and the service gets the login name of its caller from the tailnet. [`cosmic.tailscale.srv`] controls them with a
--- line in `ctl`. In a `cosmic machine`:
---
---     mount /dev/machine/tailnet /net/tailnet
---     echo 'serve notes 5640' > /net/tailnet/ctl
---
--- [`Offers.daemon`] is the tailnet of the tailscaled of this computer, and [`Member.Membership.offers`] that of a node that a
--- program controls by files. Any other [`cosmic.tailnet`] node is one by two of its methods, once it is up:
---
---     local offers <close> = Offers.new({
---       listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
---         local one, why = node:listen(port)
---         if one == nil then return nil, why end
---         return { one }
---       end,
---       whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure) return node:whois(address) end,
---     }, assert(Service.sockets()))
---     local files = Files.tree(control, offers)
---
--- A service must speak 9P2000.L, as those of [`Service.run`] do. Its files get the login name as `user` ([`Directory.At`]), such as
--- `ann@example.com`, whatever name the client gave. The machines with a tag all have the name `tagged-devices`. A connection
--- from an address that the tailnet does not know is closed, because it has no name to give.
---
--- The policy of the tailnet says who can connect. At the tailscaled of this computer, each user of this computer can connect
--- too, and has the name of the computer's owner, or `tagged-devices` if the computer has a tag.
--- @public

local connections = require("internal.cosmic.connections")
local Failure = require("cosmic.failure")
local FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep_user = require("internal.cosmic.ninep_user")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local type Tailscale = require("cosmic.tailscale")

--- The calls of a tailnet that offers need.
local record Network
  --- Listens at `port` of the addresses of this machine in the tailnet. Returns what accepts the connections, or nil and a
  --- Failure if it cannot listen there. Call it only while the machine is in the tailnet, because a node that is not yet in
  --- one cannot tell that a port is taken.
  listen: function(port: integer): ({Net.Acceptor}) | (nil, Failure)
  --- Returns who is at a numeric address, as [`Tailscale.Client.whois`] has it: false if it is nobody of the tailnet.
  whois: function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
end

--- One service at one port.
local record Offer
  --- The port.
  port: integer
  --- What serves the connections at each address.
  served: mut {connections.Served}
end

--- Closes what serves `offer`, and its connections.
local function shut(offer: Offer)
  for _, served in ipairs(offer.served) do
    served:close()
  end
end

local function complain(name: string, trouble: string)
  local _, _ = Fs.stderr:write(("tailnet: the service %s: %s\n"):format(name, trouble))
end

--- Connects to the service `name`, whose socket is in `folder` with one of the two names of [`Service.socket`], or at `name` if that is a path.
local function reach(folder: string, name: string): (Net.Conn) | (nil, Failure)
  if name:sub(1, 1) == "/" then return Net.connect(Net.unix(name)) end
  local there, why = Net.connect(Net.unix(folder .. "/" .. name .. ".sock"))
  if there ~= nil then return there end
  local plain, _ = Net.connect(Net.unix(folder .. "/" .. name))
  if plain ~= nil then return plain end
  return nil, why
end

--- Carries 9P between `near`, a client whose user is `user`, and `there`, until the client ends. The service ends then too,
--- because in 9P no direction ends alone.
local function carry(near: Net.Conn, there: Net.Conn, user: string)
  local named = ninep_user.named(user)
  local answers = Poll.spawn(function()
    local _, _ = Stream.copy(there, near)
    local _, _ = near:shutdown("write")
  end)
  local takes = true
  while true do
    local got, _ = near:read()
    if got == nil or got == false then break end
    -- What the service does not take is still read: a connection that closes with unread bytes loses the answers on their
    -- way to the client.
    if takes then
      local bytes = named:take(got)
      takes = bytes ~= nil and there:write(bytes) ~= nil
      if not takes then local _, _ = there:shutdown("write") end
    end
  end
  answers:cancel()
end

--- The services that are offered. Hold it in a `<close>` variable, or close it with `close`.
local class Offers
  type Network = Network
  type Offer = Offer

  --- The tailnet.
  network: Network
  --- The folder with the sockets of the services.
  folder: string
  --- Returns where this process has the socket that others have at a path. Nil if that is the path itself.
  find?: function(path: string): string
  --- What is offered, by the name of the service. Leave it to the calls of this class.
  mut open: mut {string: Offer}
  --- The last offer of each name that is asked for and does not listen yet.
  mut coming: mut {string: Offer}

  --- Serves one connection to the service `name`.
  function answer(self, name: string, near: Net.Conn)
    local peer = near:peer()
    local address = if peer ~= nil then peer.host or "" else "" end
    local who, unknown = self.network.whois(address)
    if who == nil then
      -- The end of the offer cancels this.
      if unknown.kind ~= "cancelled" then
        complain(name, "who is at " .. address .. " is not known: " .. unknown.message)
      end
      return
    elseif who == false then
      complain(name, address .. " is no machine of the tailnet")
      return
    end
    local there, why = reach(self.folder, if self.find ~= nil then self.find!(name) else name end)
    if there == nil then
      if why.kind ~= "cancelled" then complain(name, why.message) end
      return
    end
    local _held <close> = there
    carry(near, there, who.user.login_name)
  end

  --- Offers the service `name`, or the one whose socket is at the path `name` from the root, at `port` of this machine, in a task of [`Poll.run`]. This takes the place of an offer of it at
  --- another port. The service need not run yet: while it does not, each connection is closed, and standard error says why.
  --- Returns nil and a Failure if this cannot listen there, or if another call changes the offer meanwhile.
  function serve(self, name: string, port: integer): (true) | (nil, Failure)
    if name:sub(1, 1) ~= "/" and not FileTree.is_name(name) then
      return nil, Failure.new("no service can have that name")
    end
    if port < 1 or port > 65535 then
      return nil, Failure.new(("a port is a number from 1 to 65535, not %d"):format(port))
    end
    local before = self.open[name]
    if before ~= nil and before.port == port then
      self.coming[name] = nil
      return true
    end
    local offer: Offer = { port = port, served = {} }
    self.coming[name] = offer
    local listeners, why = self.network.listen(port)
    local last = self.coming[name] == offer
    if last then self.coming[name] = nil end
    if listeners == nil then return nil, why end
    if not last then
      for _, listener in ipairs(listeners) do
        local _, _ = listener:close()
      end
      return nil, Failure.new("another command changed the offer of " .. name)
    end
    local _ = self:stop(name)
    self.open[name] = offer
    for _, listener in ipairs(listeners) do
      local served = connections.serve(listener, function(near: Net.Conn)
        self:answer(name, near)
      end, {
        on_error = function(trouble: string) complain(name, trouble) end,
        -- This happens when the node that listens leaves the tailnet.
        on_end = function()
          if self.open[name] == offer then self.open[name] = nil end
          shut(offer)
        end,
      })
      offer.served[#offer.served + 1] = served
    end
    return true
  end

  --- Offers the service `name` no more, and ends its connections. Returns false if it was not offered.
  function stop(self, name: string): boolean
    local offer, coming = self.open[name], self.coming[name]
    self.open[name], self.coming[name] = nil, nil
    if offer ~= nil then shut(offer) end
    return offer ~= nil or coming ~= nil
  end

  --- Returns the port of each service that is offered, by its name.
  function ports(self): {string: integer}
    local out: mut {string: integer} = {}
    for name, offer in pairs(self.open) do
      out[name] = offer.port
    end
    return out
  end

  --- Stops all offers. More can follow.
  function close(self)
    local open = self.open
    self.open, self.coming = {}, {}
    for _, offer in pairs(open) do
      shut(offer)
    end
  end

  function __close(self)
    self:close()
  end
end

--- Returns what offers the services whose sockets are in `folder`, such as [`Service.sockets`], on `network`. It offers none at first. `find`
--- returns where this process has the socket that others have at a path; without it, that is the path itself.
function Offers.new(network: Network, folder: string, find?: function(path: string): string): Offers
  return { network = network, folder = folder, find = find, open = {}, coming = {} }
end

--- Listens at `port` of each address of this computer in its tailnet.
local function listen(ts: Tailscale.Client, port: integer): ({Net.Acceptor}) | (nil, Failure)
  local now, why = ts:status()
  if now == nil then return nil, why end
  if now.backend_state ~= "Running" then
    return nil, Failure.new("this computer is not in a tailnet now: `up` first")
  end
  local out: mut {Net.Acceptor} = {}
  local trouble = Failure.new("this computer has no address in its tailnet")
  for _, address in ipairs(now.addresses) do
    local one, unheard = Net.listen(Net.tcp(address, port))
    if one ~= nil then
      out[#out + 1] = one
      continue
    end
    trouble = unheard
    local errno = sys.errno_name(unheard.errno)
    -- A system without IPv6 lacks one of the addresses.
    if errno ~= "EADDRNOTAVAIL" and errno ~= "EAFNOSUPPORT" then
      for _, made in ipairs(out) do
        local _, _ = made:close()
      end
      if errno == "EACCES" and port < 1024 then
        return nil, Failure.new(("the system keeps port %d for root: use one from 1024"):format(port))
      end
      return nil, unheard
    end
  end
  if #out == 0 then return nil, trouble end
  return out
end

--- Returns the tailnet of the tailscaled that `connect` finds, such as [`Tailscale.connect`]. The system must have the addresses
--- of the tailnet, which it lacks if tailscaled runs with `--tun=userspace-networking`.
function Offers.daemon(connect: function(): (Tailscale.Client) | (nil, Failure)): Offers.Network
  return {
    listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
      local ts, why = connect()
      if ts == nil then return nil, why end
      return listen(ts, port)
    end,
    whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
      local ts, why = connect()
      if ts == nil then return nil, why end
      return ts:whois(address)
    end,
  }
end

return Offers
