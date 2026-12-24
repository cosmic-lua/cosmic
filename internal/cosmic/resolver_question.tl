--- One question put to name servers until one answers it (RFC 1035 section 4.2, RFC 5452): what
--- [`internal.cosmic.resolver`] makes a lookup of.
---
--- Each try asks one server, over a socket and with an identifier of its own: a port the system picks and 16 bits of
--- its entropy, which one who does not see the query must guess. The socket is connected, so the system drops what
--- another address sends it. A response is taken only where it has the identifier and repeats the question; an error
--- with no question ends the try and answers nothing. After [`GUESSES_MOST`] that do not, the server is asked over TCP,
--- which cannot be guessed at.
---
--- A server that is silent has a while before the next is asked too, and may still answer then. Every server is asked
--- twice. Each step reads a bounded count of datagrams, so a flood of them holds nobody.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local ResolverConfig = require("internal.cosmic.resolver_config")
local sys = require("cosmic.sys")

--- The raw socket module, cosmic.net's too.
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

--- How often each server is asked.
local ROUNDS <const> = 2

--- The most datagrams read from one socket in a step.
local READS_MOST <const> = 16

--- The datagrams that are no response to the query one try reads before it goes on over TCP.
local GUESSES_MOST <const> = 16

--- The most bytes a message has, over UDP or TCP.
local MESSAGE_MOST <const> = 65535

--- One server asked.
local record Try
  socket: raw_socket.Socket
  server: ResolverConfig.Endpoint
  --- The query's identifier.
  id: integer
  tcp: boolean
  --- What is still to be sent.
  mut unsent: string
  --- What a TCP server has sent so far, and how many bytes.
  mut parts: mut {string}
  mut size: integer
  --- The datagrams read that are no response to the query.
  mut guesses: integer
end

--- Whether two names are one, which the case of their ASCII letters does not change.
local function same_name(a: string, b: string): boolean
  return a == b or a:lower() == b:lower()
end

--- A question, asked from its first [`step`]. Closed, it holds no socket.
local class Question
  name: string
  record_type: integer
  config: ResolverConfig.Config
  --- When the caller's time is over, nil for never.
  deadline?: integer
  --- How many servers were asked, and when the next is, or the last had its time.
  mut asked: integer
  mut next_at: integer
  mut tries: mut {Try}
  --- Whether no other server is asked, and those asked have no more than the time of the last.
  mut hurried: boolean
  --- Why the last try that failed did, and whether it was the server's word.
  mut lost?: Failure
  mut declined: boolean
  mut done: boolean
  --- The response once done, whose rcode is 0 or 3; nil where the question failed, as `lost` says.
  mut message?: Dns.Message

  function __close(self)
    local tries = self.tries
    self.tries = {}
    for _, try in ipairs(tries) do
      try.socket:__close()
    end
  end

  --- Ends the question.
  function finish(self, message?: Dns.Message)
    self.done = true
    self.message = message
    self:__close()
  end

  --- Ends `try`, which failed as `why` says, `declined` being whether the server said so. The next is asked at once.
  function drop(self, try: Try, why: Failure, declined: boolean)
    for at, one in ipairs(self.tries) do
      if one == try then
        table.remove(self.tries, at)
        break
      end
    end
    try.socket:__close()
    self.lost, self.declined = why, declined
    if not self:exhausted() then self.next_at = 0 end
  end

  --- Whether no other server is to be asked.
  function exhausted(self): boolean
    return self.hurried or self.asked >= #self.config.servers * ROUNDS
  end

  --- Notes that a server could not be asked, as `why` says. The next is asked at once, where one is
  --- left; where none is, the servers still silent have the time this one had.
  function lose(self, why: Failure)
    self.lost, self.declined = why, false
    if not self:exhausted() then self.next_at = 0 end
  end

  --- How long the server asked after `before` others has until the next is asked: the config's time, twice that in the
  --- second round, and at most its share of what is left before the deadline.
  function share(self, now: integer, before: integer): integer
    local servers = #self.config.servers
    local wait = self.config.wait_ns << (before // servers)
    local deadline = self.deadline
    if deadline == nil then return wait end
    return math.min(wait, math.max(deadline - now, 0) // (servers * ROUNDS - before))
  end

  --- Asks `server`, over TCP or UDP. A server that cannot be asked is lost.
  function ask(self, server: ResolverConfig.Endpoint, tcp: boolean)
    local drawn, undrawn = Rand.entropy(2)
    if drawn == nil then
      self:lose(undrawn)
      return
    end
    local id = string.unpack(">I2", drawn)
    local query, why = Dns.encode(Dns.query(self.name, self.record_type, id))
    if query == nil then
      self:lose(why)
      return
    end
    local socket, trouble, errno = raw.start({ kind = if tcp then "tcp" else "udp" end, host = server.host,
      port = server.port, interface = server.interface })
    if socket == nil then
      self:lose(Failure.system(errno, nil, trouble))
      return
    end
    local try: Try = { socket = socket, server = server, id = id, tcp = tcp, parts = {}, size = 0, guesses = 0,
      unsent = if tcp then string.pack(">s2", query) else query end }
    self.tries[#self.tries + 1] = try
    if not tcp then self:send(try) end
  end

  --- Sends what `try` has left to send, as much as its socket takes now. Whether it goes on.
  function send(self, try: Try): boolean
    if try.unsent == "" then return true end
    local sent, trouble, errno = raw.send(try.socket:fd(), try.unsent)
    if sent == nil then
      if errno == raw.EAGAIN then return true end
      self:drop(try, Failure.system(errno, nil, trouble), false)
      return false
    end
    try.unsent = if try.tcp then try.unsent:sub(sent + 1) else "" end
    return true
  end

  --- Goes on with the server of `try` over TCP, for as long as a server asked now has.
  function over_tcp(self, try: Try)
    self:drop(try, Failure.new("name server failed"), true)
    if not self.hurried then
      local now = Clock.monotonic_ns()
      self.next_at = now + self:share(now, self.asked - 1)
    end
    self:ask(try.server, true)
  end

  --- Judges `data`, a whole message `try` received: whether it was what ended the try.
  function judge(self, try: Try, data: string): boolean
    local flags = if #data >= 4 and string.unpack(">I2", data) == try.id then string.unpack(">I2", data, 3) else 0 end
    if (flags & 0x8000) ~= 0 then
      if (flags & 0x0200) ~= 0 and not try.tcp then
        self:over_tcp(try)
        return true
      end
      local message = Dns.decode(data)
      if message == nil then
        self:drop(try, Failure.new("name server failed"), false)
        return true
      end
      local question = message.questions[1]
      if #message.questions == 1 and question ~= nil and question.type == self.record_type and
          question.class == Dns.IN and message.opcode == 0 and same_name(question.name, self.name) then
        if message.rcode == 0 or message.rcode == 3 then
          self:finish(message)
        else
          self:drop(try, Failure.new("name server failed"), true)
        end
        return true
      end
      -- A server that could not read the query, or will not, may answer with a header alone.
      if #message.questions == 0 and message.opcode == 0 and message.rcode ~= 0 and message.rcode ~= 3 then
        self:drop(try, Failure.new("name server failed"), true)
        return true
      end
    end
    try.guesses = try.guesses + 1
    if try.tcp then
      self:drop(try, Failure.new("name server failed"), false)
      return true
    end
    if try.guesses < GUESSES_MOST then return false end
    self:over_tcp(try)
    return true
  end

  --- Reads what `try`'s socket has.
  function read(self, try: Try)
    for _ = 1, if try.tcp then 1 else READS_MOST end do
      local data, trouble, errno = raw.recv(try.socket:fd(), MESSAGE_MOST)
      if data == nil then
        if errno ~= raw.EAGAIN then self:drop(try, Failure.system(errno, nil, trouble), false) end
        return
      end
      if try.tcp then
        if data == "" then
          self:drop(try, Failure.new("name server failed"), false)
          return
        end
        try.parts[#try.parts + 1] = data
        try.size = try.size + #data
        if try.size < 2 then return end
        if #(assert(try.parts[1])) < 2 then try.parts = { table.concat(try.parts) } end
        local size = string.unpack(">I2", (assert(try.parts[1])))
        if try.size < size + 2 then return end
        self:judge(try, table.concat(try.parts):sub(3, size + 2))
        return
      end
      if self:judge(try, data) then return end
    end
  end

  --- Reads and sends what the sockets are ready for, `had` being the events a wait found by descriptor, and asks the
  --- next server where it is time.
  function step(self, had: {integer: integer})
    if self.done then return end
    -- A try that ends takes itself off the list, and one that begins joins it.
    local tries: mut {Try} = {}
    for i, try in ipairs(self.tries) do
      tries[i] = try
    end
    for _, try in ipairs(tries) do
      local events = had[try.socket:fd()] or 0
      if events ~= 0 then
        local made, trouble, errno = raw.connected(try.socket:fd())
        if not made then
          self:drop(try, Failure.system(errno, nil, trouble), false)
        elseif self:send(try) and (events & ~sys.POLLOUT) ~= 0 then
          self:read(try)
        end
        if self.done then return end
      end
    end
    while true do
      local now = Clock.monotonic_ns()
      local deadline = self.deadline
      if #self.tries > 0 and now < self.next_at then return end
      if self:exhausted() then
        if #self.tries > 0 then
          -- With a deadline the servers have until then to answer, where nobody hurries.
          if deadline ~= nil and not self.hurried then return end
          self.lost, self.declined = Failure.timeout(Poll.TIMEOUT), false
        end
        self:finish(nil)
        return
      end
      if deadline ~= nil and now >= deadline then return end
      local servers = self.config.servers
      local server = assert(servers[(self.asked % #servers) + 1])
      self.next_at = now + self:share(now, self.asked)
      self.asked = self.asked + 1
      self:ask(server, self.config.tcp)
    end
  end

  --- When a step is due though no socket is ready, nil for the deadline alone.
  function due(self): integer?
    if self:exhausted() and self.deadline ~= nil and not self.hurried then return nil end
    return self.next_at
  end

  --- Appends the descriptors to wait on and the events of each.
  function watch(self, fds: mut {integer}, events: mut {integer})
    for _, try in ipairs(self.tries) do
      local fd = try.socket:fd()
      fds[#fds + 1] = fd
      events[#events + 1] = if try.unsent ~= "" then sys.POLLOUT else sys.POLLIN end
    end
  end
end

local record ResolverQuestion
  type Question = Question
end

--- The question of `name`'s records of type `record_type`, put to the servers of `config` until `deadline`. `name` is
--- one a query holds.
function ResolverQuestion.new(name: string, record_type: integer, config: ResolverConfig.Config,
                              deadline?: integer): Question
  return { name = name, record_type = record_type, config = config, deadline = deadline, asked = 0, next_at = 0,
    tries = {}, hurried = false, lost = nil, declined = false, done = false, message = nil }
end

return ResolverQuestion
