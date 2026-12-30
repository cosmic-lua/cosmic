--- @public
--- A program that an agent talks to over its standard streams, such as the Claude Code of [`cosmic.agent.claude_code`].
--- It runs on this computer ([`Program.here`]), at the other end of a Unix socket of its own ([`Program.served`]), or on
--- the machine at the other end of one ([`Program.at`]), as `cosmic machine --listen` serves one.
---
---     local start = Program.at(assert(Machine.sockets()["computer"]))
---     local program = assert(start({ "cat" }))
---     assert(program:write("hello\n"))
---     print(program:read()) -- hello
---     assert(program:close())

local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")

local record Program
  --- One that runs. It reads the standard output, and `close` ends the program.
  interface Running is Stream.Reader
    --- Writes `bytes` to its standard input.
    write: function(Running, bytes: string): (true) | (nil, Failure)
    --- Returns the last words that it wrote to its standard error, once its output has ended.
    last_words: function(Running): string
  end

  --- Starts the program `words[1]`, found in the PATH of the computer that it runs on, with the arguments after it.
  type Start = function(words: {string}): (Running) | (nil, Failure)
end

--- How much of a program's standard error is kept, in bytes.
local TAIL <const> = 4096
local EVENT <const> = Shape.record_of("cosmic.machine.Event")
--- The name of the program for the machine, which runs no other one on the same connection.
local ID <const> = "1"

--- A child of this process.
local class Here is Program.Running
  child: Child.Handle

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return assert(self.child.stdout_stream):read(max_bytes)
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    return assert(self.child.stdin_stream):write(bytes)
  end

  function last_words(self): string
    local tail = ""
    while true do
      local more = assert(self.child.stderr_stream):read()
      if more == nil or more == false then return tail end
      tail = (tail .. more):sub(-TAIL)
    end
  end

  function close(self): (true) | (nil, Failure)
    local _, _ = self.child:close()
    return true
  end
end

--- Starts a program on this computer.
function Program.here(words: {string}): (Program.Running) | (nil, Failure)
  local path, missing = Proc.find(words[1]!)
  if path == nil then return nil, missing end
  local child, why = Child.start({ path, table.unpack(words, 2) }, { stdin = "stream", stdout = "stream", stderr = "stream",
    timeout_ns = Child.FOREVER, ends_with_parent = true })
  if child == nil then return nil, why end
  local running: Here = { child = child, skip = nil }
  return running
end

--- The one program of a connection to a machine.
local class There is Program.Running
  conn: Net.Conn
  events: Stream.Lines
  mut tail: string

  function ask(self, request: Machine.Request): (true) | (nil, Failure)
    return self.conn:write(assert(Json.encode_any(request)) .. "\n")
  end

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while true do
      local line, lost = self.events:next()
      if line == nil then return nil, lost end
      if line == false then return nil, Failure.new("the machine ended before the program did") end
      local event, unread = Shape.decode_into(line, EVENT.spec)
      if event == nil then return nil, Failure.within(unread, "no machine answers there") end
      local output, refused = event.output, event.error
      if refused ~= nil then self.tail = (self.tail .. refused .. "\n"):sub(-TAIL) end
      if output ~= nil then
        local bytes, garbled = Codec.unbase64(output)
        if bytes == nil then return nil, garbled end
        if event.fd ~= 2 then return bytes end
        self.tail = (self.tail .. bytes):sub(-TAIL)
      elseif event.exit ~= nil or event.id ~= ID then
        return false
      end
    end
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    return self:ask({ id = ID, input = Codec.base64(bytes) })
  end

  function last_words(self): string
    return self.tail
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end
end

--- Returns what starts programs on the machine that listens at the Unix socket `path`, each on a connection of its own.
function Program.at(path: string): Program.Start
  return function(words: {string}): (Program.Running) | (nil, Failure)
    local conn, unreached = Net.connect(Net.unix(path))
    if conn == nil then return nil, unreached end
    local running: There = { conn = conn, events = Stream.lines(conn, math.maxinteger), tail = "", skip = nil }
    -- A machine starts programs of cosmic: its shell finds the others in the PATH.
    local asked, why = running:ask({ id = ID, start = { words = { "sh", "-c", 'exec "$@"', "sh", table.unpack(words) } } })
    if asked == nil then
      local _, _ = running:close()
      return nil, why
    end
    return running
  end
end

--- The program of a connection to a socket of its own. The bytes are those of its standard streams.
local class Served is Program.Running
  conn: Net.Conn

  --- Returns the last line of the output that is still to come, if it is no object of JSON. It says why the program failed.
  function reason(self): string?
    local pieces: mut {string} = {}
    while true do
      -- The read can fail once all is read, because the other end did not take the words.
      local piece, _ = self.conn:read()
      if not (piece is string) then break end
      pieces[#pieces + 1] = piece
    end
    local last = ""
    for line in table.concat(pieces):gmatch("[^\n]+") do
      if line:find("%S") ~= nil then last = line end
    end
    return if last == "" or last:sub(1, 1) == "{" then nil else last end
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return self.conn:read(max_bytes)
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    local sent, why = self.conn:write(bytes)
    if sent ~= nil then return true end
    -- The other end is gone, but what it said is still there.
    local said = if why.kind == "cancelled" then nil else self:reason() end
    return nil, if said ~= nil then Failure.new(said) else why end
  end

  --- Whatever went wrong came as the last line of the output.
  function last_words(self): string
    return "the connection to its socket ended"
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end
end

--- Returns what connects to the program that answers at the Unix socket `path`, once for each start. The first line that
--- it gets has the arguments as a JSON list, without the name of the program. Whoever serves the socket decides which
--- program that is and which arguments it takes. The guide `host` describes the socket.
function Program.served(path: string): Program.Start
  return function(words: {string}): (Program.Running) | (nil, Failure)
    local conn, unreached = Net.connect(Net.unix(path))
    if conn == nil then return nil, unreached end
    local running: Served = { conn = conn, skip = nil }
    local asked, why = running:write(assert(Json.encode(Json.array({ table.unpack(words, 2) }))) .. "\n")
    if asked == nil then
      local _, _ = running:close()
      return nil, why
    end
    return running
  end
end

--- Returns what starts the command `name` of the product `product`: on the machine at the socket `computer`
--- ([`cosmic.machine`]), or else on this computer. Returns nil and why if it cannot start here. `model` is one of its
--- models, and `env` reads an environment variable.
function Program.find(name: string, product: string, model: string, env: function(string): string?): (Program.Start) | (nil, Failure)
  local computer = Machine.sockets()["computer"]
  if computer ~= nil then return Program.at(computer) end
  if env("COSMIC_AGENT_HELD") == "1" then
    return nil, Failure.new(product .. " cannot run in the sandbox of this session: name its model, as in --model " .. model .. ", and the session starts without that sandbox")
  end
  if Proc.find(name) == nil then
    return nil, Failure.new(product .. " is not here: there is no " .. name .. " in the PATH")
  end
  return Program.here
end

return Program
