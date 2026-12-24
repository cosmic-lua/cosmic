--- The resolver of [`cosmic.net`]: the addresses or the records of a name, as the system's configuration
--- ([`internal.cosmic.resolver_config`]) has them looked up. A lookup asks a [`internal.cosmic.resolver_question`] of
--- each type at once, under one name after the other where there are search domains. [`Net.resolve`], [`Net.lookup`] and
--- the relay's starter run one to its end, and [`Net.dial`] takes addresses as they come.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Poll = require("cosmic.poll")
local ResolverConfig = require("internal.cosmic.resolver_config")
local ResolverQuestion = require("internal.cosmic.resolver_question")
local sys = require("cosmic.sys")

--- The most aliases followed from a name to its addresses.
local ALIASES_MOST <const> = 16

--- The longest a name is, with a dot at its end (RFC 1035).
local NAME_MOST <const> = 254

--- What a lookup is asked.
local record Request
  --- The most the lookup takes, nil for no limit beyond its own.
  timeout_ns?: integer
  --- Name servers to ask in place of the system's.
  servers?: {ResolverConfig.Endpoint}
  --- A hosts file to read in place of the system's.
  hosts?: string
  --- Whether a family whose query failed while the other's answered
  --- fails the lookup ([`cosmic.net.ResolveOptions.complete`]).
  complete?: boolean
end

--- The addresses of type `record_type` that `message` gives `name`, or the name its aliases lead to.
local function addresses_of(message: Dns.Message, name: string, record_type: integer): {string}
  local aliases: mut {string: string} = {}
  for _, record in ipairs(message.answers) do
    local target = record.target
    if record.type == Dns.CNAME and target ~= nil then
      aliases[record.name:lower()] = target:lower()
    end
  end
  local owner = name:lower()
  for _ = 1, ALIASES_MOST do
    owner = aliases[owner] or owner
  end
  local out: mut {string} = {}
  for _, record in ipairs(message.answers) do
    local address = record.address
    if record.type == record_type and address ~= nil and record.name:lower() == owner then
      out[#out + 1] = address
    end
  end
  return out
end

--- A lookup of a name, which its caller steps. Closed, it ends.
local class Lookup
  --- The names left to ask, in order, under which the first that has something answers.
  mut names: mut {string}
  --- The types asked of each: A and AAAA, or that of the records wanted.
  types: {integer}
  mut config: ResolverConfig.Config
  --- As [`Request.complete`].
  complete: boolean
  --- Whether the caller takes the addresses of one family while the other's are asked for.
  partial: boolean
  --- When the lookup ends, nil for never.
  deadline?: integer
  mut questions: {ResolverQuestion.Question}
  --- Whether each of them was read.
  mut read: mut {integer: boolean}
  --- Whether a name was found that has nothing of the types.
  mut empty: boolean
  --- What to answer where no server has the name: what the hosts file gives it, where that is asked last.
  mut fallback: {ResolverConfig.Resolved}
  --- The addresses found that [`take`] has not given, and how many were found in all.
  mut found: mut {ResolverConfig.Resolved}
  mut count: integer
  --- The response of a lookup of records.
  mut message?: Dns.Message
  mut ended: boolean
  --- Why it ended with nothing, nil where it found something or goes on.
  mut trouble?: Failure
  --- The descriptors to wait on, the events of each, and the most a wait
  --- for them may take, of a lookup that goes on.
  mut fds: {integer}
  mut events: {integer}
  mut wait_ns: integer

  function __close(self)
    local questions = self.questions
    self.questions = {}
    for _, question in ipairs(questions) do
      question:__close()
    end
  end

  --- Whether the lookup has ended.
  function done(self): boolean
    return self.ended
  end

  --- Ends the lookup, `trouble` being why where it found nothing.
  function finish(self, trouble?: Failure)
    self.ended = true
    self.fds, self.events = {}, {}
    self.trouble = trouble
    self:__close()
  end

  --- Adds `addresses` to those found.
  function add(self, addresses: {ResolverConfig.Resolved})
    for _, resolved in ipairs(addresses) do
      self.found[#self.found + 1] = resolved
      self.count = self.count + 1
    end
  end

  --- Reads what `question`, which is done, was answered.
  function learn(self, question: ResolverQuestion.Question)
    local message = question.message
    if message == nil or message.rcode ~= 0 then return end
    if question.record_type == self.types[1] and #self.types == 1 then
      if #message.answers > 0 then
        self.message = message
      else
        self.empty = true
      end
      return
    end
    local family = if question.record_type == Dns.A then "ipv4" else "ipv6" end
    local addresses: mut {ResolverConfig.Resolved} = {}
    for i, address in ipairs(addresses_of(message, question.name, question.record_type)) do
      addresses[i] = { address = address, family = family }
    end
    if #addresses == 0 then self.empty = true end
    self:add(addresses)
    -- A host whose IPv6 queries go unanswered is not to cost every lookup the whole of its time. The other way about
    -- the time is spent: an IPv6 address alone is of no use to many a host.
    if #addresses > 0 and family == "ipv4" and not self.complete and not self.partial then
      for _, other in ipairs(self.questions) do
        other.hurried = true
      end
    end
  end

  --- Ends the lookup or goes on to the next name, once every question is done.
  function settle(self)
    local failed: mut {ResolverQuestion.Question} = {}
    for _, question in ipairs(self.questions) do
      if question.message == nil then failed[#failed + 1] = question end
    end
    local first = failed[1]
    local why = if first ~= nil then first.lost or Failure.new("name server failed") else nil end
    if first ~= nil and why ~= nil and self.complete and #failed < #self.questions then
      self:finish(Failure.within(why, "the " .. (if first.record_type == Dns.A then "IPv4" else "IPv6" end) .. " lookup"))
      return
    end
    if self.count > 0 or self.message ~= nil then
      self:finish(nil)
      return
    end
    -- A server may say of a name with one label that it failed, or refuses, where it means that it has none
    -- (systemd-resolved does), so the domains are asked all the same.
    local soft = why == nil or (first ~= nil and first.declined and not first.name:find(".", 1, true))
    if not soft or (why ~= nil and #self.names == 0 and not self.empty) then
      self:finish(why)
      return
    end
    self:next_name()
  end

  --- Asks the next name, or ends where none is left.
  function next_name(self)
    self:__close()
    local name = table.remove(self.names, 1)
    if name == nil then
      self:add(self.fallback)
      if self.count > 0 then
        self:finish(nil)
      elseif not self.empty then
        self:finish(Failure.new("name not found"))
      else
        self:finish(Failure.new(if #self.types == 1 then "name has no record of that type" else "name has no address" end))
      end
      return
    end
    local questions: mut {ResolverQuestion.Question} = {}
    for i, record_type in ipairs(self.types) do
      questions[i] = ResolverQuestion.new(name, record_type, self.config, self.deadline)
    end
    self.questions, self.read = questions, {}
  end

  --- Reads and asks what it can now, `events` being what a wait found at `fds`, nil for none.
  function step(self, fds?: {integer}, events?: {integer})
    local had: mut {integer: integer} = {}
    if fds ~= nil and events ~= nil then
      for i, fd in ipairs(fds) do
        had[fd] = events[i] or 0
      end
    end
    while not self.ended do
      local open = false
      for i, question in ipairs(self.questions) do
        question:step(had)
        if question.done and self.read[i] ~= true then
          self.read[i] = true
          self:learn(question)
        end
        open = open or not question.done
      end
      had = {}
      if open then break end
      self:settle()
    end
    if self.ended then return end
    local left = Clock.left(self.deadline)
    if left == 0 then
      self:finish(if self.count > 0 and not self.complete then nil else Failure.timeout(Poll.TIMEOUT) end)
      return
    end
    local now = Clock.monotonic_ns()
    local wait = left or Poll.MOST_NS
    local watched, wanted: mut {integer}, mut {integer} = {}, {}
    for _, question in ipairs(self.questions) do
      if not question.done then
        question:watch(watched, wanted)
        local due = question:due()
        if due ~= nil then wait = math.min(wait, math.max(due - now, 0)) end
      end
    end
    self.fds, self.events, self.wait_ns = watched, wanted, math.min(wait, Poll.MOST_NS)
  end

  --- The addresses found since the last call.
  function take(self): {ResolverConfig.Resolved}
    local found = self.found
    self.found = {}
    return found
  end
end

local record Resolver
  type Lookup = Lookup
  type Request = Request
  type Endpoint = ResolverConfig.Endpoint
  type Resolved = ResolverConfig.Resolved
end

--- Gives the addresses of a name that stands for this host, `localhost` or one under it (RFC 6761 section 6.3), which no
--- server is asked: to those `found`, the hosts file's, adds a loopback address of each family it has none of.
local function own_addresses(found: mut {ResolverConfig.Resolved})
  local had: mut {string: boolean} = {}
  for _, resolved in ipairs(found) do
    had[resolved.family] = true
  end
  if had["ipv4"] ~= true then found[#found + 1] = { address = "127.0.0.1", family = "ipv4" } end
  if had["ipv6"] ~= true then found[#found + 1] = { address = "::1", family = "ipv6" } end
end

--- The names to ask for `name`, whose `labels` those are, under the domains of `config`: as written first where it has
--- the dots, and last where not; alone where it ends with a dot. A name that a domain makes too long is left out.
local function names_of(name: string, labels: {string}, config: ResolverConfig.Config): mut {string}
  local written = assert(Dns.name(labels))
  if name:sub(-1) == "." then return { written } end
  local names: mut {string} = {}
  for _, domain in ipairs(config.domains) do
    local under = Dns.labels(written .. "." .. domain)
    if under ~= nil then
      local whole = Dns.name(under)
      if whole ~= nil then names[#names + 1] = whole end
    end
  end
  table.insert(names, if #labels - 1 >= config.ndots then 1 else #names + 1 end, written)
  return names
end

--- Starts looking `name` up, or fails at once: its addresses, or its records of `record_type`. Whether it is `partial`
--- is as [`Lookup.partial`] says.
local function started(name: string, request: Request, partial: boolean, record_type?: integer): Lookup
  local lookup: Lookup = {
    names = {}, types = if record_type ~= nil then { record_type } else { Dns.A, Dns.AAAA } end,
    config = ResolverConfig.plain({}), complete = request.complete == true, partial = partial,
    deadline = Clock.deadline(request.timeout_ns), questions = {}, read = {}, empty = false, fallback = {}, found = {},
    count = 0, message = nil, ended = false, trouble = nil, fds = {}, events = {}, wait_ns = 0,
  }
  local bytes = if record_type == nil then Ip.address(name) else nil end
  if bytes ~= nil then
    lookup:add({ ResolverConfig.resolved(bytes) })
    lookup:finish(nil)
    return lookup
  end
  local labels = if name ~= "" and #name <= NAME_MOST and not name:find("[%z%%]") then Dns.labels(name) else nil end
  local hosts = request.hosts or "/etc/hosts"
  if labels == nil or hosts:find("\0", 1, true) ~= nil then
    lookup:finish(Failure.system(sys.EINVAL))
    return lookup
  end
  local last = labels[#labels] or ""
  -- A name of Tor's, which DNS is not to be asked of (RFC 7686).
  if last:lower() == "onion" then
    lookup:finish(Failure.new("name not found"))
    return lookup
  end
  local servers = request.servers
  if servers ~= nil then
    lookup.config = ResolverConfig.plain(servers)
  else
    local config, why = ResolverConfig.system()
    if config == nil then
      lookup:finish(why)
      return lookup
    end
    lookup.config = config
  end
  local files, dns: integer?, integer?
  for at, source in ipairs(lookup.config.sources) do
    if source == "files" then files = at else dns = at end
  end
  if record_type == nil then
    local text = if files ~= nil then Fs.read(hosts) else nil end
    local found: mut {ResolverConfig.Resolved} = {}
    if text ~= nil then found = ResolverConfig.hosts_addresses(text, assert(Dns.name(labels))) end
    if last:lower() == "localhost" then
      own_addresses(found)
      dns = nil
    end
    if #found > 0 and (dns == nil or (files ~= nil and files < dns)) then
      lookup:add(found)
      lookup:finish(nil)
      return lookup
    end
    lookup.fallback = found
  end
  -- What nsswitch.conf says of hosts is for addresses alone.
  if dns ~= nil or record_type ~= nil then lookup.names = names_of(name, labels, lookup.config) end
  lookup:next_name()
  lookup:step(nil, nil)
  return lookup
end

--- Runs `lookup` until it has ended: true, or nil and why, where the task is cancelled or, outside one, a signal is
--- caught.
local function run(lookup: Lookup): (true) | (nil, Failure)
  while not lookup:done() do
    local had, why = Poll.wait_any(lookup.fds, lookup.events, lookup.wait_ns)
    if had == nil and why.kind ~= "timeout" then return nil, why end
    lookup:step(if had ~= nil then lookup.fds else nil end, had)
  end
  return true
end

--- Looks `name`, a host name or a numeric address, up. In a task of [`Poll.run`] only that task waits for the lookup, up
--- to `request.timeout_ns`; anywhere else it holds the thread, and a signal an open [`Signal.guard`] catches ends it.
--- Every socket is closed however the call ends, a task cancelled in its wait included. Returns every address, the IPv4
--- ones first, or nil and what went wrong, where there is none: [`Poll.TIMEOUT`] where the time ran out,
--- "interrupted" where a guard caught a signal, [`Poll.CANCELLED`] for a task cancelled, "name not found", "name has no
--- address", "name server failed", "Invalid argument", or the system's words ("Connection refused" where every server
--- refuses). A `complete` lookup that one family failed says which first: "the IPv6 lookup: name server failed".
function Resolver.addresses(name: string, request: Request): ({ResolverConfig.Resolved}) | (nil, Failure)
  local lookup <close> = started(name, request, false)
  local ran, why = run(lookup)
  if ran == nil then return nil, why end
  local trouble = lookup.trouble
  if trouble ~= nil then return nil, trouble end
  local found = lookup:take()
  local ordered: mut {ResolverConfig.Resolved} = {}
  for _, family in ipairs({ "ipv4", "ipv6" }) do
    for _, resolved in ipairs(found) do
      if resolved.family == family then ordered[#ordered + 1] = resolved end
    end
  end
  return ordered
end

--- Starts looking `name` up as [`Resolver.addresses`] does, for a caller that steps the lookup and takes what each
--- family has as it comes (`request.complete` does not apply).
function Resolver.start(name: string, request: Request): Lookup
  return started(name, { ...request, complete = false }, true)
end

--- Asks for the records of type `record_type` (1 to 65535) that `name` has, as [`Resolver.addresses`] runs its lookup,
--- and returns the whole response. `request.hosts` and `request.complete` do not apply. Fails as that does, with "name
--- has no record of that type" in place of "name has no address".
function Resolver.records(name: string, record_type: integer, request: Request): (Dns.Message) | (nil, Failure)
  local lookup <close> = started(name, { ...request, complete = false }, false, record_type)
  local ran, why = run(lookup)
  if ran == nil then return nil, why end
  local message = lookup.message
  if message == nil then return nil, lookup.trouble or Failure.new("name server failed") end
  return message
end

--- The addresses of type `record_type` ([`Dns.A`] or [`Dns.AAAA`]) that `message` gives `name`, or the name its
--- aliases lead to.
function Resolver.addresses_of(message: Dns.Message, name: string, record_type: integer): {string}
  return addresses_of(message, name, record_type)
end

--- The name servers that resolv.conf, or `resolv_conf` in its place, names, or 127.0.0.1 where it names none. Nil and
--- why where it cannot be read.
function Resolver.nameservers(resolv_conf?: string): ({ResolverConfig.Endpoint}) | (nil, Failure)
  local config, why = ResolverConfig.system(resolv_conf)
  if config == nil then return nil, why end
  return config.servers
end

return Resolver
