--- The keys of a person that the programs of a machine use and are not told ([`cosmic.machine`]). Its programs reach https hosts
--- through a proxy of the machine, on this computer's loopback ([`cosmic.net.proxy`]). A connection to a host that has a key
--- ends here: the request is made again with the key in it, as a sandbox's relay does for a `credential` grant
--- ([`internal.cosmic.relay_credential`]). Any other connection passes through as it is, to where this process would have
--- connected.
---
--- The services that a person signs in to ([`Machine.Service`] of [`cosmic.machine`]) go the same way: their tokens become keys
--- ([`internal.cosmic.machine_sign_ins`]).
---
--- The keys come from the client of a machine, or from a store that each connection asks ([`cosmic.factotum.srv`]).
---
--- The programs trust an authority of the machine's own, which signs for the hosts that have a key and is kept in memory
--- alone. The proxy asks for a password, as each user of this computer reaches its port.
---
--- A page has no such proxy, because its programs have no connections but those of the browser. There the client asks for the
--- key of each request instead ([`Machine.Asked`]). It runs a machine for this alone, beside the one with the programs.

local Certificate = require("internal.cosmic.relay_certificate")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Config = require("internal.cosmic.relay_config")
local SignIns = require("internal.cosmic.machine_sign_ins")
local Connection = require("internal.cosmic.connection")
local Credential = require("internal.cosmic.relay_credential")
local Env = require("cosmic.env")
local Environment = require("cosmic.http.proxy")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.net.proxy")
local RelayStart = require("internal.cosmic.relay_start")
local sys = require("cosmic.sys")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")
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

--- The variables that name a proxy for plain HTTP, which the machine does not replace.
local PLAIN <const>: {string} = { "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }

--- Connects to `host` as a program with the environment `env` does for https: through the proxy that it names, if it names one.
local function direct(env: {string: string}, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
  local proxy, unread = Environment.of("https", host, function(name: string): string?
    return env[name]
  end)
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

--- A request that the client makes itself, and what the machine says of it ([`Machine.Asked`] and [`Machine.Signed`] of [`cosmic.machine`]).
local record Asked
  url: string
  method: string
  headers: {string: string}
  body?: string
end

local record Signed
  headers: {string: string}
  answer?: Credential.Answer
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
  --- Connects to a host. It does not go through this proxy, whose variables this process can have by then.
  dial: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
end

--- What a store has for a host.
local record Found
  --- The key.
  value: string
  --- The hosts whose names stand for the key at this host; nil for this host alone.
  names?: {string}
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

--- Returns the answer to `asked` if it asks by one of `names` for the key of `name`, which is `unfit`.
local function without(name: string, names: {string}, unfit: string, asked: Credential.Asked): Credential.Answer?
  local put = Credential.put_in(asked.headers, held_as(name, names, "", "\0"), math.maxinteger)
  if #put.names == 0 then return nil end
  return { status = 502, body = assert(Json.encode({ message = "the key for " .. name .. " is " .. unfit })) }
end

local class Keys
  --- What a program's environment has beside the machine's, to use the keys.
  env: {string: string}
  --- Nil in a page.
  way?: Way
  --- The keys, by the host.
  values: mut {string: string}
  --- Returns the key that the store has for a host, or false if it has none.
  find: function(host: string): (Found | false) | (nil, Failure)
  --- What the store gave last, by the host.
  found: mut {string: Found}
  --- The services.
  sign_ins: mut {SignIns.SignIn}
  --- Tells the client what to store of a sign-in.
  tell: function(host: string, state: string, key?: string)
  --- Where a request goes that ends here, by the host.
  hosts: mut {string: Credential.To}
  --- What accepts connections, and the task of each connection and each request to sign.
  tasks: mut {Poll.Task: boolean}

  --- Keeps `value` as the key for `host`, or with nil forgets the one that is there.
  function keep(self, host: string, value?: string): (true) | (nil, Failure)
    local name = host:lower()
    -- In a page, the client checks the name and the key.
    local checks = self.way ~= nil
    if checks and not nameable(name) then return nil, Failure.new(UNNAMED) end
    if value == nil then
      self.values[name] = nil
      return self:settle(name)
    end
    local unfit = if checks then RelayStart.secret_problem(value) else "" end
    if unfit ~= "" then return nil, Failure.new("the key for " .. name .. " is " .. unfit) end
    self.values[name] = value
    return self:settle(name)
  end

  --- Has the requests to `name` end here if the host has a key or is one of a service.
  function settle(self, name: string): (true) | (nil, Failure)
    local way = self.way
    if way == nil then return true end
    local own = self.values[name]
    local found = if own == nil then self.found[name] else nil end
    local value = own or (if found ~= nil then found.value else nil end)
    local names: {string} = if found ~= nil then found.names or { name } else { name } end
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
      local signed, unsigned = way.authority.sign({ name })
      if signed == nil then return nil, unsigned end
      pair = signed
    end
    -- The store takes each key that some header can carry, and the client's are checked already.
    local unfit = if found ~= nil and found.unfit ~= nil then found.unfit elseif value ~= nil then RelayStart.secret_problem(value) else "" end
    local held: mut {Config.Credential} = if value ~= nil and unfit == "" then held_as(name, names, value, string.rep("*", #value)) else {} end
    self.hosts[name] = { host = name, held = held, trust = way.trust, pair = pair, certs = if before ~= nil then before.certs else nil end,
      dial = way.dial, head_ns = HEAD_NS, idle_ns = IDLE_NS,
      first = if unfit == "" and #served == 0 then nil else function(asked: Credential.Asked): Credential.Answer?
        for _, one in ipairs(served) do
          local answer = one:first(name, asked, self.values[name] == nil and value ~= nil)
          if answer ~= nil then return answer end
        end
        return if unfit ~= "" then without(name, names, unfit, asked) else nil end
      end end }
    return true
  end

  --- Takes a service, in place of the one with the same host.
  function serve(self, service: SignIns.Service): (true) | (nil, Failure)
    local way = self.way
    local made, why = SignIns.new(service, {
      trust = if way ~= nil then way.trust else nil end,
      dial = if way ~= nil then way.dial else nil end,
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

  --- Puts the key into `asked`, a request that the client makes itself, or answers it.
  function sign(self, asked: Asked): (Signed) | (nil, Failure)
    local url, why = Url.parse(asked.url)
    if url == nil then return nil, why end
    local name = url.host:lower() .. (if url.port ~= nil and url.port ~= 443 then ":" .. tostring(url.port) else "" end)
    local headers: mut {string: string} = {}
    for header, value in pairs(asked.headers) do
      headers[header:lower()] = value
    end
    for _, one in ipairs(self.sign_ins) do
      if one.host == name then one:renew() end
    end
    for _, one in ipairs(self.sign_ins) do
      if one:has(name) then
        local answer = one:first(name, { method = asked.method, path = url.path, headers = headers, body = function(most: integer): string?
          local body = asked.body or ""
          return if #body > most then nil else body end
        end })
        if answer ~= nil then return { headers = {}, answer = answer } end
      end
    end
    local value = self.values[name]
    local put = Credential.put_in(headers, { { name = name, host = name, given = "key:" .. name, value = value or "",
      placeholder = string.rep("\0", #(value or " ")) } }, math.maxinteger)
    if value == nil and #put.names > 0 then
      return nil, Failure.new("there is no key for " .. name)
    end
    return { headers = headers }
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
    local way = assert(self.way)
    local lower = host:lower()
    if port == 443 and nameable(lower) then
      local value, _ = self.find(lower)
      -- If the store cannot be read, the last key of the host stays, and the other hosts need none.
      local now = if value == nil then self.found[lower] elseif value == false then nil else value end
      local was = self.found[lower]
      if (now == nil) ~= (was == nil) or (now ~= nil and was ~= nil and (now.value ~= was.value or now.unfit ~= was.unfit)) then
        if now ~= nil then self.found[lower] = now else self.found[lower] = nil end
        local settled, unsettled = self:settle(lower)
        if settled == nil then return nil, unsettled end
      end
    end
    local to = if port == 443 then self.hosts[lower] else nil end
    if to == nil then return direct(way.env, host, port, timeout_ns) end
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
    -- A token for renewal works only once, so the client must hear of the new one.
    for _, one in ipairs(self.sign_ins) do
      one.ending = true
    end
    for _, one in ipairs(self.sign_ins) do
      one:rests()
    end
    self:drop()
  end

  --- Does what `close` does, but waits for no sign-in, as a task that is killed cannot wait. Safe to call more than once.
  function drop(self)
    local way = self.way
    if way ~= nil then
      local _, _ = way.listener:close()
    end
    for task in pairs(self.tasks) do
      task:kill()
    end
    if way ~= nil then
      local _, _ = Fs.remove_tree(way.dir)
    end
  end
end

local record MachineKeys
  type Keys = Keys
  type Asked = Asked
  type Signed = Signed
  type Found = Found
end

--- Starts the proxy, except in a page, with no key of a client yet. `tell` receives what the client stores of a sign-in. Each
--- connection to a host asks `find` for the key of the host, if `find` is given: it returns false if there is none. `beside` is
--- the proxy whose variables this process has, if it has them: this one then reaches the network as that one does, past it. In
--- a task of [`Poll.run`].
function MachineKeys.open(tell: function(host: string, state: string, key?: string),
                          find?: function(host: string): (Found | false) | (nil, Failure), beside?: Keys): (Keys) | (nil, Failure)
  local finds = find or function(_: string): Found | false return false end
  if Pages.browser then
    return { env = {}, way = nil, values = {}, find = finds, found = {}, sign_ins = {}, tell = tell, hosts = {}, tasks = {} }
  end
  local outside = if beside ~= nil then beside.way else nil end
  local trust, untrusted: string?, string = nil, ""
  if outside ~= nil then
    trust = outside.trust
  else
    trust, untrusted = RelayStart.trust()
  end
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
  local own = if outside ~= nil then outside.env else Env.all() end
  local function dial(host: string, port: integer): (Net.Conn) | (nil, Failure)
    return direct(own, host, port, CONNECT_NS)
  end
  local env: mut {string: string} = {}
  for _, name in ipairs(PROXY) do
    env[name] = ("http://machine:%s@127.0.0.1:%d"):format(password, assert(listener.address.port))
  end
  local plain = false
  for _, name in ipairs(PLAIN) do
    plain = plain or (own[name] or "") ~= ""
  end
  -- A host in these would get the name in place of its key.
  -- TODO: do this beside a proxy for plain HTTP too, once the machine's proxy stands in for that one.
  if not plain then
    for _, name in ipairs(PAST) do
      env[name] = ""
    end
  end
  for _, name in ipairs(Certificate.VARIABLES) do
    env[name] = dir .. "/" .. RelayStart.TRUSTED
  end
  local keys: Keys = { env = env, way = { authority = authority, trust = trust, dir = dir, listener = listener, env = own, dial = dial }, values = {},
    find = finds, found = {}, sign_ins = {}, tell = tell,
    hosts = {}, tasks = {} }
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
