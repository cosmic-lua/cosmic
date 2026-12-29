--- The keys of a person that the programs of a machine use and are not told ([`cosmic.machine`]). Its programs reach https hosts
--- through a proxy of the machine, on this computer's loopback ([`cosmic.net.proxy`]). A connection to a host that has a key
--- ends here: the request is made again with the key in it, as a sandbox's relay does for a `credential` grant
--- ([`internal.cosmic.relay_credential`]). Any other connection passes through as it is, to where this process would have
--- connected.
---
--- The services that a person signs in to ([`Machine.Service`] of [`cosmic.machine`]) go the same way: their tokens become keys
--- ([`internal.cosmic.machine_sign_ins`]).
---
--- The programs trust an authority of the machine's own, which signs for the hosts that have a key and is kept in memory
--- alone. The proxy asks for a password, as each user of this computer reaches its port.

local Certificate = require("internal.cosmic.relay_certificate")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Config = require("internal.cosmic.relay_config")
local SignIns = require("internal.cosmic.machine_sign_ins")
local Connection = require("internal.cosmic.connection")
local Credential = require("internal.cosmic.relay_credential")
local Environment = require("cosmic.http.proxy")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.net.proxy")
local RelayStart = require("internal.cosmic.relay_start")
local sys = require("cosmic.sys")
local Tls = require("cosmic.tls")
local Wasm = require("internal.cosmic.wasm")
local raw = require("internal.cosmic.socket")

local HEAD_NS <const> = Clock.seconds(10)
--- As long as the proxy itself waits: a model may think for minutes before it answers.
local IDLE_NS <const> = Clock.hours(1)

--- The variables that name the proxy to a program.
local PROXY <const>: {string} = { "https_proxy", "HTTPS_PROXY" }

--- Connects to `host` as a program of this process's own environment does for https: through the proxy that it names, where it names one.
local function direct(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
  local proxy, unread = Environment.of("https", host)
  if proxy == nil then
    if unread ~= "" then return nil, Failure.new(unread) end
    return Net.dial(host, port, { timeout_ns = timeout_ns })
  end
  local deadline = Clock.monotonic_ns() + timeout_ns
  local client: Tls.Client? = nil
  if proxy.scheme == "https" then
    local made, unmade = Tls.client({ alpn = { "http/1.1" } })
    if made == nil then return nil, unmade end
    client = made
  end
  local conn, why = Net.dial(proxy.host, proxy.port, { timeout_ns = timeout_ns, tls = client })
  if conn == nil then
    return nil, Failure.within(why, "the proxy that " .. proxy.variable .. " names")
  end
  local open, shut = Environment.tunnel(conn, proxy, host, port, deadline)
  if not open then
    local _, _ = conn:close()
    return nil, Failure.within(shut, "the proxy that " .. proxy.variable .. " names")
  end
  conn:set_timeout(nil)
  return conn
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

local UNNAMED <const> = "a key is for the name of a host, such as api.example.com"

--- Whether `name` can be that of a host with a key.
local function nameable(name: string): boolean
  return name:find("^[%w.-]+$") ~= nil and Ip.address(name) == nil
end

local class Keys
  --- What a program's environment has beside the machine's, to use the keys.
  env: {string: string}
  --- The keys, by the host.
  values: mut {string: string}
  --- The services.
  sign_ins: mut {SignIns.SignIn}
  --- Tells the client what to store of a sign-in.
  tell: function(host: string, state: string, key?: string)
  --- Where a request goes that ends here, by the host.
  hosts: mut {string: Credential.To}
  authority: Certificate.Authority
  trust: string
  --- The directory of the certificates that the programs trust.
  dir: string
  listener: Net.Listener
  --- What accepts connections, and each one's own task.
  tasks: mut {Poll.Task: boolean}

  --- Keeps `value` as the key for `host`, or with nil forgets the one that is there.
  function keep(self, host: string, value?: string): (true) | (nil, Failure)
    local name = host:lower()
    if not nameable(name) then return nil, Failure.new(UNNAMED) end
    if value == nil then
      self.values[name] = nil
      return self:settle(name)
    end
    local unfit = RelayStart.secret_problem(value)
    if unfit ~= "" then return nil, Failure.new("the key for " .. name .. " is " .. unfit) end
    self.values[name] = value
    return self:settle(name)
  end

  --- Has the requests to `name` end here if the host has a key or is one of a service.
  function settle(self, name: string): (true) | (nil, Failure)
    local value = self.values[name]
    local served: mut {SignIns.SignIn} = {}
    for _, one in ipairs(self.sign_ins) do
      if one:has(name) then served[#served + 1] = one end
    end
    if value == nil and #served == 0 then
      self.hosts[name] = nil
      return true
    end
    local before = self.hosts[name]
    local pair = if before ~= nil then before.pair else nil end
    if pair == nil then
      local signed, unsigned = self.authority.sign({ name })
      if signed == nil then return nil, unsigned end
      pair = signed
    end
    local held: mut {Config.Credential} = {}
    if value ~= nil then
      held[1] = { name = "key:" .. name, host = name, given = "key:" .. name, value = value, placeholder = string.rep("*", #value) }
    end
    self.hosts[name] = { host = name, held = held, trust = self.trust, pair = pair, certs = if before ~= nil then before.certs else nil end,
      dial = nil, head_ns = HEAD_NS, idle_ns = IDLE_NS,
      first = if #served == 0 then nil else function(asked: Credential.Asked): Credential.Answer?
        for _, one in ipairs(served) do
          local answer = one:first(name, asked)
          if answer ~= nil then return answer end
        end
        return nil
      end end }
    return true
  end

  --- Takes a service, in place of the one with the same host.
  function serve(self, service: SignIns.Service): (true) | (nil, Failure)
    local made, why = SignIns.new(service, {
      trust = self.trust,
      key = function(host: string): string? return self.values[host] end,
      keep = function(host: string, state: string, key?: string): (true) | (nil, Failure)
        local kept, unkept = self:keep(host, key)
        if kept == nil then return nil, unkept end
        self.tell(host, state, key)
        return true
      end,
    })
    if made == nil then return nil, why end
    if not nameable(made.host) then return nil, Failure.new(UNNAMED) end
    local names = made:hosts()
    for i, one in ipairs(self.sign_ins) do
      if one.host == made.host then
        for _, name in ipairs(one:hosts()) do
          names[#names + 1] = name
        end
        table.remove(self.sign_ins, i)
        break
      end
    end
    self.sign_ins[#self.sign_ins + 1] = made
    for _, name in ipairs(names) do
      local settled, unsettled = self:settle(name)
      if settled == nil then return nil, unsettled end
    end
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
    local to = if port == 443 then self.hosts[host:lower()] else nil end
    if to == nil then return direct(host, port, timeout_ns) end
    local near, far, why = joined()
    if near == nil or far == nil then return nil, why end
    self:runs(function()
      local held <close> = far
      local name = host:lower()
      for _, one in ipairs(self.sign_ins) do
        -- A new token gives the host a new place.
        if one.host == name then one:renew() end
      end
      local _ = Credential.exchange(held, "", self.hosts[name] or to, true)
    end)
    return near
  end

  --- Ends the proxy and what goes through it, and removes the certificates.
  function close(self)
    local _, _ = self.listener:close()
    -- A token for renewal works only once, so the client must hear of the new one.
    for _, one in ipairs(self.sign_ins) do
      one.ending = true
    end
    for _, one in ipairs(self.sign_ins) do
      one:rests()
    end
    for task in pairs(self.tasks) do
      task:kill()
    end
    local _, _ = Fs.remove_tree(self.dir)
  end
end

local record MachineKeys
  type Keys = Keys
end

--- Starts the proxy, with no key yet. `tell` receives what the client stores of a sign-in. In a task of [`Poll.run`].
function MachineKeys.open(tell: function(host: string, state: string, key?: string)): (Keys) | (nil, Failure)
  if Pages.browser then
    return nil, Failure.new("in a page, the page keeps the keys (keys.mjs) and not the machine")
  end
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
  local env: mut {string: string} = {}
  for _, name in ipairs(PROXY) do
    env[name] = ("http://machine:%s@127.0.0.1:%d"):format(password, assert(listener.address.port))
  end
  for _, name in ipairs(Certificate.VARIABLES) do
    env[name] = dir .. "/" .. RelayStart.TRUSTED
  end
  local keys: Keys = { env = env, values = {}, sign_ins = {}, tell = tell, hosts = {}, authority = authority, trust = trust, dir = dir, listener = listener, tasks = {} }
  local options: Proxy.Options = { password = password, timeouts = { idle_ns = IDLE_NS },
    dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      return keys:reach(host, port, timeout_ns)
    end }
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
