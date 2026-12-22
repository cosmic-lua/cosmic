--- The name servers the system's resolver configuration names, as
--- numeric endpoints ([`Net.nameservers`]); and the loop that runs a
--- lookup, which [`Net.resolve`], [`Net.lookup`] and the relay's starter
--- share.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Address = require("cosmic.relay.address")

--- The raw socket module, cosmic.net's too.
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

--- What a lookup that failed with `errno` says, `trouble` being the
--- core's words.
local function said(trouble: string, errno: integer): string
  if errno == raw.ETIMEDOUT then return Poll.TIMEOUT end
  if errno == raw.EINTR then return "interrupted" end
  return trouble
end

--- A lookup of a name's addresses that its caller runs, taking those of
--- one family while the other's are still asked for: what [`Net.dial`]
--- races. Closed, it ends the lookup.
local class Asking
  name: string
  --- As [`resolv.Request`] has them.
  servers?: string
  hosts?: string
  --- When the lookup ends, nil for never.
  deadline?: integer
  --- nil once closed.
  mut lookup?: raw_socket.Lookup
  --- The addresses found that [`take`] has not given.
  mut found: mut {raw_socket.Resolved}
  --- Whether the lookup of each family has ended.
  mut four: boolean
  mut six: boolean
  --- Why it ended with no address, "" where it found one or goes on.
  mut trouble: string
  --- The descriptors to wait on, the events of each, and the most a wait
  --- for them may take, of a lookup that goes on.
  mut fds: {integer}
  mut events: {integer}
  mut wait_ns: integer

  function __close(self)
    local lookup = self.lookup
    self.lookup = nil
    if lookup ~= nil then lookup:close() end
  end

  --- Whether every family's lookup has ended.
  function done(self): boolean
    return self.four and self.six
  end

  --- Ends the lookup, `trouble` being why where it found nothing.
  function finish(self, trouble: string)
    self.four, self.six = true, true
    self.fds, self.events = {}, {}
    self.trouble = trouble
    self:__close()
  end

  --- Hands the lookup the events a wait found at `fds`, nil for none, and
  --- reads what it has.
  function step(self, fds?: {integer}, events?: {integer})
    local lookup = self.lookup
    if lookup == nil then return end
    local done, watched, wanted, timer_ms = lookup:step(fds, events)
    local found, four, six = lookup:partial()
    -- A family's addresses are listed once its lookup ends.
    for _, resolved in ipairs(found) do
      local known = if resolved.family == "ipv4" then self.four else self.six end
      if not known then self.found[#self.found + 1] = resolved end
    end
    self.four, self.six = four, six
    if done then
      local whole, why, errno = lookup:result()
      if whole ~= nil then
        self:finish("")
      elseif lookup:searches() and errno ~= raw.ETIMEDOUT and Clock.left(self.deadline) ~= 0 then
        -- The search domains are left, and which failure goes on to them is
        -- c-ares's to say: a lookup in one piece, which asks the name as
        -- written once more, does.
        self:start(false)
      else
        self:finish(said(why, errno))
      end
      return
    end
    local left = Clock.left(self.deadline)
    if left == 0 then
      self:finish(Poll.TIMEOUT)
      return
    end
    self.fds, self.events = watched, wanted
    self.wait_ns = if timer_ms >= 0 then Clock.ms(timer_ms) else Clock.ms(100) end
    if left ~= nil then self.wait_ns = math.min(self.wait_ns, left) end
  end

  --- Starts the lookup, each family apart where `apart` and the name
  --- allows it, and steps it once.
  function start(self, apart: boolean)
    self:__close()
    self.four, self.six = false, false
    local lookup, why, errno = raw.lookup(self.name, Poll.milliseconds(Clock.left(self.deadline)), self.servers,
      self.hosts, false, nil, apart)
    if lookup == nil then
      self:finish(said(why, errno))
      return
    end
    self.lookup = lookup
    self:step(nil, nil)
  end

  --- Waits `ns` at most for the lookup alone: true, or nil and why, where
  --- the task is cancelled or, outside one, a signal is caught.
  function pause(self, ns: integer): (true) | (nil, Failure)
    local lookup = self.lookup
    if Poll.in_task() or lookup == nil then return Clock.sleep(ns) end
    local waited, why, errno = lookup:wait(Poll.milliseconds(ns))
    if not waited then return nil, Failure.of_words(said(why, errno)) end
    return true
  end

  --- The addresses found since the last call.
  function take(self): {raw_socket.Resolved}
    local found = self.found
    self.found = {}
    return found
  end
end

local record resolv
  type Asking = Asking

  --- One address a name resolves to ([`Net.Resolved`]).
  type Resolved = raw_socket.Resolved

  --- What [`resolv.lookup`] is asked.
  record Request
    --- The most the lookup takes, nil for no limit beyond c-ares's own.
    timeout_ns?: integer
    --- Name servers to ask in place of the system's, as c-ares writes them.
    servers?: string
    --- A hosts file to read in place of the system's.
    hosts?: string
    --- Whether a family whose query failed while the other's answered
    --- fails the lookup ([`Net.ResolveOptions.complete`]).
    complete?: boolean
  end

  --- One numeric endpoint: a numeric `host`, a `port` and, for a
  --- link-local IPv6 server, its `interface` ([`Net.Endpoint`]).
  record Endpoint
    host: string
    port: integer
    interface?: string
  end
end

--- One entry of c-ares's server list: the numeric host, the TCP port
--- and the interface of a link-local IPv6 server, or nil for an entry of
--- none of the list's forms. c-ares writes the interface after the port
--- (`[fe80::1]:53%eth0`), or inside the brackets of its URI form
--- (`dns://[fe80::1%eth0]:53`, written where the TCP port differs); it is
--- read as c-ares reads one, any name of its own characters, so that an
--- interface [`Net.resolve`] would not take still lists.
function resolv.nameserver_of(entry: string): resolv.Endpoint?
  local host, port, rest: string?, string?, string?
  local interface: string? = nil
  local uri = entry:match("^dns://(.*)$")
  if uri ~= nil then
    local tcp = uri:match("[?&]tcpport=(%d+)")
    local scoped: string?
    host, scoped, port, rest = uri:match("^%[([%x:%.]+)(%%?[^%]]*)%]:(%d+)(.*)$")
    if host == nil then host, port, rest = uri:match("^([%d%.]+):(%d+)(.*)$") end
    if scoped ~= nil and scoped ~= "" then interface = scoped:sub(2) end
    if rest ~= nil and rest:sub(1, 1) == "?" then rest = "" end
    port = tcp or port
  else
    host, port, rest = entry:match("^%[([%x:%.]+)%]:(%d+)(.*)$")
    if host == nil then host, port, rest = entry:match("^([%d%.]+):(%d+)(.*)$") end
    if rest ~= nil and rest ~= "" then
      interface = rest:match("^%%(.*)$")
      if interface == nil then return nil end
      rest = ""
    end
  end
  if host == nil or port == nil or rest ~= "" then return nil end
  if interface ~= nil and (interface:find("^[%w%.%-_\\:{}]+$") == nil or #interface > 63 or
      not host:find(":", 1, true)) then
    return nil
  end
  local number = math.tointeger(tonumber(port))
  if number == nil or number < 1 or number > 65535 or Address.parse(host) == nil then
    return nil
  end
  return { host = host, port = number, interface = interface }
end

--- Whether `host`, a numeric IPv6 address, is link-local (fe80::/10), the
--- servers c-ares asks on an interface alone.
function resolv.link_local(host: string): boolean
  local bytes = Address.parse(host)
  return bytes ~= nil and #bytes == 16 and bytes[1] == 0xfe and (assert(bytes[2]) & 0xc0) == 0x80
end

--- Whether `name` may name an interface in a server list that
--- [`Net.resolve`] writes: 1 to 15 letters, digits, `.`, `-` and `_`
--- (a Linux interface name is at most 15 bytes, IFNAMSIZ less its NUL),
--- or an interface's index in digits; none of the list's own
--- punctuation.
function resolv.interface_name(name: string): boolean
  return #name >= 1 and #name <= 15 and name:find("^[%w%.%-_]+$") ~= nil
end

--- The entry of c-ares's server list that names `server`: its host, in
--- brackets when IPv6, its port and, for a link-local server, its
--- interface after a "%".
function resolv.server_entry(server: resolv.Endpoint): string
  local host = if server.host:find(":", 1, true) then "[" .. server.host .. "]" else server.host end
  local entry = host .. ":" .. tostring(server.port)
  if server.interface ~= nil then entry = entry .. "%" .. server.interface end
  return entry
end

--- The name servers the system's configuration names, as [`Net.resolve`]
--- reads it (resolv.conf; on macOS, the system's DNS configuration alone,
--- which `resolv_conf` does not replace), each a numeric endpoint at its
--- TCP port, 53 for every server resolv.conf names, and a link-local
--- one with the interface it is reached on. With none configured, the
--- resolver's default, 127.0.0.1 at 53. Nil and why where they cannot be
--- listed: the system's words where the configuration cannot be read.
--- @param resolv_conf string|nil A resolv.conf to read in place of the system's
--- @return {Endpoint}|nil The servers
--- @return string Why there are none, "" otherwise
function resolv.nameservers(resolv_conf?: string): {resolv.Endpoint}?, string
  local listed, trouble = raw.nameservers(resolv_conf)
  if listed == nil then return nil, trouble end
  local servers: mut {resolv.Endpoint} = {}
  for entry in listed:gmatch("[^,]+") do
    local server = resolv.nameserver_of(entry)
    if server == nil then
      return nil, "net: the resolver lists a server as " .. entry
    end
    servers[#servers + 1] = server
  end
  if #servers == 0 then
    return nil, "net: the resolver lists no name server"
  end
  return servers, ""
end

--- Runs `lookup` until it is done, up to `timeout_ns` from now: true, or
--- nil and why it ended first.
local function run(lookup: raw_socket.Lookup, timeout_ns?: integer): true?, string
  local deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
  local in_task = Poll.in_task()
  local ready_fds, ready_events: {integer}?, {integer}?
  while true do
    local done, fds, events, timer_ms = lookup:step(ready_fds, ready_events)
    ready_fds, ready_events = nil, nil
    if done then return true, "" end
    local left = if deadline ~= nil then deadline - Clock.monotonic_ns() else nil end
    if left ~= nil and left <= 0 then return nil, Poll.TIMEOUT end
    local timer_ns = if timer_ms >= 0 then Clock.ms(timer_ms) else Clock.ms(100) end
    local wait_ns = timer_ns
    if left ~= nil and left <= timer_ns then wait_ns = left end
    if in_task then
      if #fds == 0 then
        local waited, because = Clock.sleep(wait_ns)
        if not waited then return nil, because.message end
      else
        local answers, because = Poll.ready(fds, events, wait_ns)
        if answers ~= nil then
          ready_fds, ready_events = fds, answers
        elseif because.kind == "cancelled" then
          return nil, because.message
        end
      end
    else
      local waited, because, number = lookup:wait(Poll.milliseconds(wait_ns))
      if not waited then return nil, said(because, number) end
    end
  end
end

--- Looks `name` up as the system's resolver would, running the lookup
--- c-ares keeps ([`raw_socket.Lookup`]) to its end. In a task of [`Poll.run`] every
--- wait goes through the run, so only that task waits for the lookup, up
--- to `request.timeout_ns`; anywhere else it holds the thread, and a
--- signal an open [`Signal.guard`] catches ends it. The lookup, and every
--- socket c-ares holds for it, is closed however the call ends, a task
--- cancelled in its wait included.
--- @param name string The host name or numeric address
--- @param request resolv.Request What to ask
--- @return {raw_socket.Resolved}|nil Every address, at least one
--- @return string What went wrong, when there are none: [`Poll.TIMEOUT`]
--- where the time ran out, "interrupted" where a guard caught a signal,
--- [`Poll.CANCELLED`] for a task cancelled, "name not found", "name has no
--- address", "name server failed", "Invalid argument", or the system's
--- words ("Connection refused" where every server refuses); a
--- `complete` lookup that one family failed says which first: "the IPv6
--- lookup: name server failed"
function resolv.lookup(name: string, request: resolv.Request): {raw_socket.Resolved}?, string
  local timeout_ns = request.timeout_ns
  local lookup, why, errno = raw.lookup(name, Poll.milliseconds(timeout_ns), request.servers, request.hosts,
    request.complete)
  if lookup == nil then return nil, said(why, errno) end
  local _closing <close> = lookup
  local ran, because = run(lookup, timeout_ns)
  if ran == nil then return nil, because end
  if request.complete == true then
    local family, failed, failed_number = lookup:incomplete()
    if family ~= nil then
      return nil, "the " .. (if family == "ipv4" then "IPv4" else "IPv6" end) .. " lookup: " ..
        said(failed, failed_number)
    end
  end
  local found, trouble, number = lookup:result()
  if found == nil then return nil, said(trouble, number) end
  return found, ""
end

--- Starts looking `name` up as [`resolv.lookup`] does (`request.complete`
--- does not apply). A name asked under search domains first, or in the
--- hosts file, has both families' addresses at once.
function resolv.ask(name: string, request: resolv.Request): resolv.Asking
  local timeout_ns = request.timeout_ns
  local asking: resolv.Asking = {
    name = name, servers = request.servers, hosts = request.hosts, deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end,
    lookup = nil, found = {}, four = false, six = false, trouble = "", fds = {}, events = {}, wait_ns = 0,
  }
  asking:start(true)
  return asking
end

--- Asks for the records of type `record_type` that `name` has, as
--- [`resolv.lookup`] runs its lookup, and returns the whole response,
--- the bytes of a DNS message. `request.hosts` and `request.complete` do
--- not apply.
--- @param name string The name
--- @param record_type integer The type, 1 to 65535
--- @param request resolv.Request What to ask
--- @return string|nil The response
--- @return string What went wrong, when there is none, as
--- [`resolv.lookup`] says it; "name has no record of that type" in place
--- of "name has no address"
function resolv.records(name: string, record_type: integer, request: resolv.Request): string?, string
  local timeout_ns = request.timeout_ns
  local lookup, why, errno = raw.lookup(name, Poll.milliseconds(timeout_ns), request.servers, nil, nil,
    record_type)
  if lookup == nil then return nil, said(why, errno) end
  local _closing <close> = lookup
  local ran, because = run(lookup, timeout_ns)
  if ran == nil then return nil, because end
  local answer, trouble, number = lookup:answer()
  if answer == nil then return nil, said(trouble, number) end
  return answer, ""
end

return resolv
