--- @public
--- Unix sockets of this computer as files, for the programs of another one or of a machine: a program connects to a socket,
--- and reads and writes with the calls that it uses for any file. The names are those of a protocol in `/net` of Plan 9. A
--- program that speaks 9P at its socket needs none of this ([`Directory.mount`]).
---
---     assert(Unix.run("unix"))
---
--- serves them at [`Service.socket`] of `unix` until a signal ends the program. [`Unix.open`] gives the same files as a part
--- for [`cosmic.directory`]. Whoever can open them can connect to any socket that the program which serves them can.
---
--- `README` there says what each file is, and how to ask a server ([`Service.readme`]).
---
--- [`Unix.relay`] is for a program that can only connect to a Unix socket: it listens at one, and carries each connection
--- over these files.

local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local Fs = require("cosmic.fs")
local clones = require("internal.cosmic.clones")
local shared_stream = require("internal.cosmic.shared_stream")
local sys = require("cosmic.sys")

--- The file `README`.
local README <const> = [[
Connects to the Unix sockets of the computer that serves this.

# Files

    clone        each open takes a new id, and opens the `ctl` of that id
    ID/ctl       a read gives the id. A write takes the lines below
    ID/data      opens after `connect`. A read gives what the other end says, and a write goes to it. The other end sees
                 that no more comes when the last program that had `data` open to write closes it, and nobody can open
                 it to write after that. So a shell that writes more than once keeps it open: `exec 3> $id/data`
    ID/status    a JSON object: `id`, `state` ("open", or "connected", also after the other end has closed) and `path`

Once no program has a file of an id open, its connection ends and the id is gone. `status` does not count for that.

# The lines of ID/ctl

    connect PATH    connects to the socket at PATH, which begins with `/`. The write fails if nobody listens there. An id
                    connects once: open `clone` again for another connection
    hangup          ends the connection at once, also for a program that waits for the other end to take its bytes

# Example

Ask a server, and read its answer:

    { read id; echo connect /run/cert.sock >&0; echo hello > $id/data; cat $id/data; } <> clone
]]

--- What `ID/status` gives.
local record Status
  id: string
  state: string
  path?: string
end

--- What has one id.
local class Link
  id: string
  mut conn?: Net.Conn
  mut said?: shared_stream.SharedStream
  mut path?: string
  --- Held during a connect, and during a write.
  turn: Poll.Lock
  --- The number of opens of `data` that write, and whether the last one has closed.
  mut writers: integer
  mut told: boolean
  mut over: boolean

  function connect(self, path: string): (true) | (nil, Failure)
    if path:sub(1, 1) ~= "/" then return nil, Failure.new("use: connect PATH, from the root") end
    local held, unheld = self.turn:acquire()
    if held == nil then return nil, unheld end
    local _ <close> = Defer.new(function() self.turn:release() end)
    if self.conn ~= nil then
      return nil, Failure.new("this id has had its connection: open clone for another one")
    end
    local made, why = Net.connect(Net.unix(path))
    if made == nil then return nil, why end
    if self.over then
      local _, _ = made:close()
      return nil, Failure.new("the id is gone")
    end
    self.conn, self.said, self.path = made, shared_stream.new(made), path
    return true
  end

  --- Takes one line of `ctl`.
  function take(self, name: string, value: string): (true) | (nil, Failure)
    if name == "connect" then return self:connect(value) end
    if name == "hangup" then
      self:close()
      return true
    end
    return nil, Failure.new("ctl takes connect and hangup, not " .. name)
  end

  --- Opens `data`.
  function open(self, writes: boolean): (Directory.Open) | (nil, Failure)
    local conn, said = self.conn, self.said
    if conn == nil or said == nil then return nil, Failure.new("connect PATH comes first") end
    if writes then
      if self.told then
        return nil, Failure.new("the last writer of data has closed it, so no more can be written")
      end
      self.writers = self.writers + 1
    end
    return {
      read = shared_stream.reads(function(): (shared_stream.SharedStream) | (nil, Failure)
        return said
      end),
      write = function(bytes: string): (true) | (nil, Failure)
        local held, unheld = self.turn:acquire()
        if held == nil then return nil, unheld end
        local _ <close> = Defer.new(function() self.turn:release() end)
        return conn:write(bytes)
      end,
      close = function(_: boolean): true
        if not writes then return true end
        self.writers = self.writers - 1
        if self.writers == 0 then
          self.told = true
          local _, _ = conn:shutdown("write")
        end
        return true
      end,
    }
  end

  function status(self): string
    local status: Status = { id = self.id, state = if self.conn ~= nil then "connected" else "open" end, path = self.path }
    return assert(Json.encode_any(status)) .. "\n"
  end

  function close(self)
    self.over = true
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:close() end
  end
end

local record Unix
end

--- Returns the folder with `clone` and the ids, as a part for [`Directory.serve`] or [`Service.folder`]. Call it in a task
--- of [`Poll.run`]. It makes each connection with the rights of this process.
---
---     local sockets <close> = assert(Directory.serve("/net/unix", Unix.open()))
function Unix.open(): Service.At
  return clones.folder(README, function(id: string, keeps: clones.Keeps): clones.One
    local link: Link = {
      id = id, conn = nil, said = nil, path = nil, turn = Poll.lock("unix: outside a task"), writers = 0, told = false, over = false,
    }
    local control = Service.control(function(): string return id .. "\n" end,
      function(name: string, value: string): (true) | (nil, Failure)
        return link:take(name, value)
      end)
    return {
      files = {
        ctl = keeps(assert(control("", ""))),
        data = keeps({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
          return link:open(how.writes)
        end }),
        status = Service.file({ read = function(): string return link:status() end }),
      },
      close = function() link:close() end,
    }
  end)
end

--- Serves the Unix sockets of this computer as the service `name` until a signal comes ([`Service.run`]). The connections
--- end with it.
--- @entry a program that gives out the sockets of its computer
function Unix.run(name: string): (true) | (nil, Failure)
  return Service.run(name, Unix.open)
end

--- Carries the connection `near` to the socket `path` over the files in `folder`, until both directions have ended. As with any
--- relay, one end that has gone is seen by the other only when that one writes or closes.
local function carry(near: Net.Conn, folder: string, path: string): (true) | (nil, Failure)
  local function open(name: string, flags: integer): (integer) | (nil, Failure)
    local whole = folder .. "/" .. name
    local fd, why, errno = sys.open(whole, flags)
    if fd == nil then return nil, Failure.of_errno(errno, why, whole) end
    return fd
  end
  local function close(fd: integer) local _, _ = sys.close(fd) end

  local ctl, unopened = open("clone", sys.O_RDWR)
  if ctl == nil then return nil, unopened end
  -- A task of its own ends the connection, because a task that is killed, as this one is by a signal, cannot wait for its turn
  -- to say so. A write that waits for the far end goes on until then.
  local over = false
  local ends = Poll.notifier()
  local _ = Poll.spawn(function()
    while not over do
      local _, _ = ends:wait()
    end
    local _, _ = sys.write(ctl, "hangup\n")
    close(ctl)
  end)
  local _ctl <close> = Defer.new(function()
    over = true
    ends:notify_all()
  end)
  local id, unread, read_errno = sys.read(ctl, 100)
  if id == nil then return nil, Failure.of_errno(read_errno, unread, folder .. "/clone") end
  local data = (id:match("^%S+") or "") .. "/data"
  local connected, refused, connect_errno = sys.write(ctl, "connect " .. path .. "\n")
  if connected == nil then return nil, Failure.of_errno(connect_errno, refused, path) end
  local from, unheard = open(data, sys.O_RDONLY)
  if from == nil then return nil, unheard end
  local _from <close> = Defer.new(function() close(from) end)
  local to, mute = open(data, sys.O_WRONLY)
  if to == nil then return nil, mute end
  local asks = Poll.spawn(function()
    local _to <close> = Defer.new(function() close(to) end)
    if Stream.copy(near, Stream.to_fd(to)) ~= nil then return end
    -- The next write of the near program fails on Linux. macOS takes it and throws its bytes away. The program can still read
    -- the answer. A write that waits for room goes on only once what came before it is taken.
    local _, _ = near:shutdown("read")
    repeat
      local got, _ = near:read()
    until got == nil or got == false
  end)
  -- This does not wait for the task, because nothing can in a task that is killed.
  local _asks <close> = Defer.new(function() asks:cancel() end)
  local answer = Stream.from_fd(from)
  while true do
    local got, lost = answer:read()
    if got == nil then return nil, lost end
    if got == false then break end
    -- The near program may leave before it has the whole answer.
    if near:write(got) == nil then return true end
  end
  local _, _ = near:shutdown("write")
  local _, _ = asks:join()
  return true
end

--- Listens at the Unix socket `at`, and carries each connection to the socket `path` over `folder`, which has the files of
--- [`Unix.open`], until a signal comes. This is for a program that can only connect to a Unix socket. In a page whose
--- computer gives it `/n/unix`, this gives the page's programs the socket of a proxy on the computer:
---
---     assert(Unix.relay("/run/cert.sock", "/n/unix", "/Users/ann/cert.sock"))
---
--- Each direction ends on its own, as at the socket itself. The signal ends the open connections too. A connection that cannot
--- be carried ends, and standard error says why.
--- @entry a program that gives one socket of another computer
function Unix.relay(at: string, folder: string, path: string): (true) | (nil, Failure)
  return Net.serve{
    listeners = { Net.unix(at) },
    listen = { mode = 0x180, stale = "replace" },
    grace_ns = 0,
    serve = function(near: Net.Conn)
      local carried, why = carry(near, folder, path)
      if carried == nil then local _, _ = Fs.stderr:write("unix: " .. tostring(why) .. "\n") end
    end,
  }
end

return Unix
