--- The keys of a person that the programs of a machine use and are not told ([`cosmic.machine`]). Its programs reach https hosts
--- through a proxy of the machine, on this computer's loopback ([`cosmic.net.proxy`]). A connection to a host that has a key
--- ends here: the request is made again with the key in it, as a sandbox's relay does for a `credential` grant
--- ([`internal.cosmic.relay_credential`]). Any other connection passes through as it is, to where this process would have
--- connected, or to a network that the machine is in by itself, such as a tailnet.
---
--- The keys come from a store that each connection asks ([`cosmic.factotum.srv`]).
---
--- The programs trust an authority of the machine's own, which signs for the hosts that have a key and is kept in memory
--- alone. The proxy asks for a password, as each user of this computer reaches its port.
---
--- In a page, the browser makes the requests, and no connections. The proxy refuses a host with no key that no network of the machine
--- takes, and the program then asks the browser itself ([`internal.cosmic.page_stream`]). The proxy has the browser make the
--- requests with a key. A page can also put the keys in by itself ([`cosmic.factotum.page`]).

local Certificate = require("internal.cosmic.relay_certificate")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Config = require("internal.cosmic.relay_config")
local Connection = require("internal.cosmic.connection")
local Credential = require("internal.cosmic.relay_credential")
local Env = require("cosmic.env")
local Environment = require("cosmic.http.proxy")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.net.proxy")
local RelayStart = require("internal.cosmic.relay_start")
local sys = require("cosmic.sys")
local Tls = require("cosmic.tls")
local Pages = require("internal.cosmic.page_stream")
local Wasm = require("internal.cosmic.wasm")
local raw = require("internal.cosmic.socket")

local HEAD_NS <const> = Clock.seconds(10)
--- As long as [`cosmic.http`] waits for a connection.
local CONNECT_NS <const> = Clock.seconds(30)
--- As long as the proxy itself waits: a model may think for minutes before it answers.
local IDLE_NS <const> = Clock.hours(1)

--- The variables that name the proxy to a program.
local PROXY <const>: {string} = { "https_proxy", "HTTPS_PROXY" }

--- The variables with the hosts that a program reaches without a proxy. The machine's proxy heeds those of its own environment.
local PAST <const>: {string} = { "no_proxy", "NO_PROXY" }

--- What those have for the programs of a machine: the names of this computer, whose servers need no proxy and have no key.
local OWN <const> = "localhost,127.0.0.1,::1"

--- The variables that name a proxy for plain HTTP. The machine replaces only that of another machine.
local PLAIN <const>: {string} = { "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }

--- The address of the proxy of a machine, as its programs have it.
local MACHINES <const> = "^http://machine:%x+@127%.0%.0%.1:%d+$"

--- Returns the failure for `host`, which a page cannot connect to: the browser makes requests to it, and no connections.
local function beyond(host: string): Failure
  return Proxy.outside(host .. " is not on a tailnet of this page, and the browser lets a page connect to no host by itself")
end

--- Connects to `host` as a program with the environment `env` does for `scheme`, "https" or "http": through the proxy that it names, if it names one.
local function direct(env: {string: string}, scheme: string, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
  local proxy, unread = Environment.of(scheme, host, function(name: string): string?
    return env[name]
  end)
  if proxy == nil then
    if unread ~= "" then return nil, Failure.new(unread) end
    -- The browser makes the https requests of a page, also where the page has a way for other connections.
    if Pages.browser and port == 443 then return nil, beyond(host) end
    local conn, why = Net.dial(host, port, { timeout_ns = timeout_ns, proxy = false })
    if conn ~= nil then return conn end
    return nil, if Pages.browser and why.errno == sys.ENOENT then beyond(host) else why end
  end
  local conn, why = Environment.reach(proxy, host, port, function(to: string, at: integer, client?: Tls.Client, by?: integer): (Net.Conn) | (nil, Failure)
    return Net.dial(to, at, { timeout_ns = Clock.left(by), tls = client, proxy = false })
  end, Clock.monotonic_ns() + timeout_ns)
  if conn == nil then
    return nil, if Pages.browser and why.errno == sys.EACCES then beyond(host) else why end
  end
  conn:set_timeout(nil)
  return conn
end

--- Returns what connects by `network`, and by [`direct`] to each host that `network` does not take.
local function onward(env: {string: string}, network: Proxy.Dial, scheme: string): Proxy.Dial
  return Proxy.or_direct(network, function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    return direct(env, scheme, host, port, timeout_ns)
  end)
end

--- Returns the two ends of a connection within this process, or nil twice and a [`Failure`].
local function joined(): Net.Conn?, Net.Conn?, Failure
  local none <const> = Failure.new("")
  if not Wasm.here then
    local pair, why = raw.pair()
    if pair == nil then return nil, nil, Failure.new("a socket pair: " .. why) end
    return Connection.new(pair[1]!, nil), Connection.new(pair[2]!, nil), none
  end
  -- WebAssembly has no socket pairs.
  local listener, unheard = Net.listen(Net.tcp("127.0.0.1", 0))
  if listener == nil then return nil, nil, unheard end
  local _ <close> = listener
  local near, unmet = Net.connect(listener.address)
  if near == nil then return nil, nil, unmet end
  local far, untaken = listener:accept()
  if far == nil then
    local _, _ = near:close()
    return nil, nil, untaken
  end
  return near, far, none
end

--- Whether `name` can be that of a host with a key.
local function nameable(name: string): boolean
  return name:find("^[%w.-]+$") ~= nil and Ip.address(name) == nil
end

--- The proxy, and what its programs trust.
local record Way
  authority: Certificate.Authority
  trust: string
  --- The directory of the certificates that the programs trust.
  dir: string
  listener: Net.Listener
  --- The environment that says how to reach the network.
  env: {string: string}
  --- Connects to a host by a network of the machine's own, or fails with [`Proxy.outside`] if that does not take the host.
  network: Proxy.Dial
  --- Connects to a host. It does not go through this proxy, whose variables this process can have by then.
  dial: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
end

--- A key that a store has for a host.
local record Found
  --- The key.
  value: string
  --- The names that stand for the key at this host: `key:NAME` is in place of it.
  names: {string}
  --- Why the key cannot be used now, after "the key for HOST is"; nil if it can.
  unfit?: string
end

--- Returns `value` under each of `names`, for requests to `host`.
local function held_as(host: string, names: {string}, value: string, placeholder: string): mut {Config.Credential}
  local out: mut {Config.Credential} = {}
  for i, name in ipairs(names) do
    out[i] = { name = "key:" .. name, host = host, given = "key:" .. name, value = value, placeholder = placeholder }
  end
  return out
end

--- Returns true if a store gave the same keys in `a` and `b`.
local function same(a: {Found}, b: {Found}): boolean
  if #a ~= #b then return false end
  for i, one in ipairs(a) do
    local other = b[i]!
    if one.value ~= other.value or one.unfit ~= other.unfit or table.concat(one.names, " ") ~= table.concat(other.names, " ") then
      return false
    end
  end
  return true
end

--- Returns the answer to a request with `headers` if it asks by one of `names` for the key of `name`, which is `unfit`.
local function without(name: string, names: {string}, unfit: string, headers: {string: string}): Credential.Answer?
  local copy: mut {string: string} = {}
  for one, value in pairs(headers) do
    copy[one] = value
  end
  local put = Credential.put_in(copy, held_as(name, names, "", "\0"), math.maxinteger)
  if #put.names == 0 then return nil end
  return { status = 502, body = assert(Json.encode({ message = "the key for " .. name .. " is " .. unfit })) }
end

local class Keys
  --- What a program's environment has beside the machine's, to use the keys.
  env: {string: string}
  way: Way
  --- Returns the keys that the store has for a host.
  find: function(host: string): ({Found}) | (nil, Failure)
  --- What the store gave last, by the host, if that is a key or more.
  found: mut {string: {Found}}
  --- Where a request goes that ends here, by the host.
  hosts: mut {string: Credential.To}
  --- What accepts connections, and the task of each connection.
  tasks: mut {Poll.Task: boolean}

  --- Has the requests to `name` end here if the store has a key for the host.
  function settle(self, name: string): (true) | (nil, Failure)
    local way = self.way
    local found = self.found[name]
    if found == nil then
      self.hosts[name] = nil
      return true
    end
    local before = self.hosts[name]
    local pair = if before ~= nil then before.pair else nil end
    if pair == nil then
      local signed, unsigned = way.authority.sign({ name })
      if signed == nil then return nil, unsigned end
      pair = signed
    end
    -- The store takes each key that some header can carry.
    local held: mut {Config.Credential} = {}
    local unfit: mut {Found} = {}
    for _, one in ipairs(found) do
      local trouble = one.unfit or RelayStart.secret_problem(one.value)
      if trouble == "" then
        for _, credential in ipairs(held_as(name, one.names, one.value, string.rep("*", #one.value))) do
          held[#held + 1] = credential
        end
      else
        unfit[#unfit + 1] = { ...one, unfit = trouble }
      end
    end
    self.hosts[name] = { host = name, held = held, trust = way.trust, pair = pair, certs = if before ~= nil then before.certs else nil end,
      dial = way.dial, head_ns = HEAD_NS, idle_ns = IDLE_NS,
      first = if #unfit == 0 then nil else function(headers: {string: string}): Credential.Answer?
        for _, one in ipairs(unfit) do
          local answer = without(name, one.names, one.unfit!, headers)
          if answer ~= nil then return answer end
        end
        return nil
      end end }
    return true
  end

  --- Runs `body` in a task of its own, which [`close`] ends.
  function runs(self, body: function())
    local task: mut {Poll.Task} = {}
    task[1] = Poll.spawn(function()
      -- What a connection raises ends that one alone.
      local _, _ = pcall(body)
      local own = task[1]
      if own ~= nil then self.tasks[own] = nil end
    end)
    self.tasks[task[1]!] = true
  end

  --- A connection to `host`: to this process, where the host has a key.
  function reach(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local way = self.way
    local lower = host:lower()
    if port == 443 and nameable(lower) then
      local now, _ = self.find(lower)
      -- If the store cannot be read, the last keys of the host stay, and the other hosts need none.
      if now ~= nil and not same(now, self.found[lower] or {}) then
        if #now > 0 then self.found[lower] = now else self.found[lower] = nil end
        local settled, unsettled = self:settle(lower)
        if settled == nil then return nil, unsettled end
      end
    end
    local to = if port == 443 then self.hosts[lower] else nil end
    if to == nil then return onward(way.env, way.network, "https")(host, port, timeout_ns) end
    local near, far, why = joined()
    if near == nil or far == nil then return nil, why end
    self:runs(function()
      local held <close> = far
      local _ = Credential.exchange(held, "", to, true)
    end)
    return near
  end

  --- Ends the proxy and what goes through it, and removes the certificates. Safe to call more than once.
  function close(self)
    local way = self.way
    local _, _ = way.listener:close()
    for task in pairs(self.tasks) do
      task:kill()
    end
    local _, _ = Fs.remove_tree(way.dir)
  end
end

local record MachineKeys
  type Keys = Keys
  type Found = Found
end

--- Starts the proxy, in a task of [`Poll.run`]. Each connection to a host asks `find` for the keys of the host, and it returns an
--- empty list if there are none. `network` is a network that the machine is in by itself: it connects to the hosts that it takes, and fails with
--- [`Proxy.outside`] for the others.
function MachineKeys.open(find: function(host: string): ({Found}) | (nil, Failure), network?: Proxy.Dial): (Keys) | (nil, Failure)
  local trust, untrusted = RelayStart.trust()
  if trust == nil then return nil, Failure.new(untrusted) end
  local authority, unmade = Certificate.authority()
  if authority == nil then return nil, unmade end
  local random, why = sys.entropy(24)
  if random == nil then return nil, Failure.new("the password of the machine's proxy: " .. why) end
  local password = Codec.hex(random)
  local listener, unheard = Net.listen(Net.tcp("127.0.0.1", 0))
  if listener == nil then return nil, unheard end
  local dir, unwritten = RelayStart.trusting(authority.pem, Certificate.VARIABLES)
  if dir == nil then
    local _, _ = listener:close()
    return nil, Failure.new(unwritten)
  end
  local own = Env.all()
  local inside: Proxy.Dial = network or function(host: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
    return nil, Proxy.outside(host)
  end
  local function dial(host: string, port: integer): (Net.Conn) | (nil, Failure)
    local conn, unmet = onward(own, inside, "https")(host, port, CONNECT_NS)
    if conn ~= nil then return conn end
    if Pages.browser and Proxy.is_outside(unmet) then
      -- TODO: follow a redirect here. The browser does not say where it leads, so a request with a key that is led elsewhere fails.
      return Pages.connect("tls:" .. Ip.authority(host, port), CONNECT_NS)
    end
    return nil, unmet
  end
  local env: mut {string: string} = {}
  local address = ("http://machine:%s@127.0.0.1:%d"):format(password, assert(listener.address.port))
  for _, name in ipairs(PROXY) do
    env[name] = address
  end
  local plain = false
  for _, name in ipairs(PLAIN) do
    local value = own[name] or ""
    plain = plain or (value ~= "" and value:find(MACHINES) == nil)
  end
  -- A host in these would get the name in place of its key.
  -- TODO: do this beside a proxy for plain HTTP too, once the machine's proxy stands in for that one.
  if not plain then
    -- Programs then reach the machine's own network by plain HTTP too. Few of them heed the name in capitals, and curl does not.
    env["http_proxy"], env["HTTP_PROXY"] = address, address
    for _, name in ipairs(PAST) do
      env[name] = OWN
    end
  end
  for _, name in ipairs(Certificate.VARIABLES) do
    env[name] = dir .. "/" .. RelayStart.TRUSTED
  end
  local keys: Keys = { env = env, way = { authority = authority, trust = trust, dir = dir, listener = listener, env = own, network = inside, dial = dial },
    find = find, found = {}, hosts = {}, tasks = {} }
  -- The computer can have a proxy for https alone.
  local plainly = onward(own, inside, "http")
  local options: Proxy.Options = { password = password, timeouts = { idle_ns = IDLE_NS },
    dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      -- A machine in this one asks for the target of a plain HTTP request as for any other.
      -- TODO: know them at other ports too, which go to the proxy for https now: that machine could forward the request itself.
      if port == 80 then return plainly(host, port, timeout_ns) end
      return keys:reach(host, port, timeout_ns)
    end,
    dial_plain = plainly }
  keys:runs(function()
    while true do
      local conn, none = listener:accept()
      if conn == nil then
        if none.kind == "closed" or none.kind == "cancelled" then return end
        -- Such as one descriptor too many.
        local _, _ = Clock.sleep(Clock.ms(50))
        continue
      end
      keys:runs(function()
        local open <close> = conn
        Proxy.serve(open, options)
      end)
    end
  end)
  return keys
end

return MachineKeys
