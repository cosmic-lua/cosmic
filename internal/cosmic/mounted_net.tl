--- The connections that another program makes by the files of `/net` ([`cosmic.net.srv`]), for [`Net.dial`].
---
--- A dial opens `/net/tcp/clone`, writes `connect HOST!PORT`, and then asks for the socket, which a program on the same
--- computer sends whole: what goes over the connection then touches no file. Where that cannot be, as in a web page or for
--- files of another computer, the connection is the file `data`. There a read that may wait for less time than a trip to that
--- computer takes gets nothing, also if there is something.

local Address = require("cosmic.relay.address")
local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local HostName = require("cosmic.net.host_name")
local Ip = require("cosmic.net.ip")
local Poll = require("cosmic.poll")
local raw = require("internal.cosmic.socket")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")
local Wasm = require("internal.cosmic.wasm")

local CLONE <const> = "/net/tcp/clone"
--- How long the program that serves can take to send a socket.
local FETCH_NS <const> = Clock.seconds(5)
--- How long the program that serves has to end a dial that was given up: in a run, where the end of the run waits for that
--- and the dial does not, and outside one, where the dial waits.
local GRACE_NS <const> = Clock.seconds(10)
local GRACE_OUTSIDE_NS <const> = Clock.ms(500)
--- The least time that a read of `data` waits, which is enough for an answer of this computer.
local READ_LEAST_NS <const> = Clock.ms(10)
--- How often [`FileStream.wait_gone`] looks.
local LOOK_NS <const> = Clock.ms(100)
--- The most bytes that one read asks for.
local CHUNK <const> = 65536

local record MountedNet
  --- [`Net.connect`], which this module cannot load, as that one loads this.
  type Connect = function(address: raw.Address, opts?: Connection.ConnectOptions): (Connection.Conn) | (nil, Failure)
end

local function failed(what: string, why: string, errno: integer): Failure
  if errno == sys.EINTR then return Failure.cancelled(Poll.CANCELLED) end
  return Failure.of_errno(errno, what .. why)
end

--- Returns the address that a file of `/net` has as `HOST!PORT`, or nil if it is none.
local function address_of(text: string?): raw.Address?
  local host, digits = (text or ""):match("^([^!%s]+)!(%d+)$")
  local port = math.tointeger(tonumber(digits))
  if host == nil or port == nil or port == 0 or port > 65535 then return nil end
  return { kind = "tcp", host = host, port = port }
end

--- Calls `does`, which a cancel of its task ends, for at most `limit_ns`, nil for no limit. Returns nil and a [`Failure`] if that
--- time passes first or this task is cancelled. If a cancel does not end `does`, `cut` is what does, once the time has passed.
local function bounded(limit_ns: integer?, does: function(), cut?: function()): (true) | (nil, Failure)
  local running, parks = Waits.run, Waits.parks
  -- A task that is killed, or a coroutine of a task, can start no other.
  local bare = running ~= nil and parks ~= nil and running() ~= 0 and not parks()
  if bare or (limit_ns == nil and (cut == nil or not Poll.in_task())) then
    does()
    return true
  end
  local late: Failure? = nil
  Poll.within(function()
    local task = Poll.spawn(does)
    local joined, why = task:join(limit_ns)
    if joined ~= nil then return end
    late = why
    task:cancel()
    if cut ~= nil and why.kind == "timeout" then Poll.spawn(cut) end
  end)
  local why = late
  if why ~= nil then return nil, why end
  return true
end

--- Returns what the file `name` of the connection `folder` has, "" if it cannot be read, or nil if this task is cancelled.
local function word(folder: string, name: string): string?
  local fd, _, unopened = sys.open(folder .. "/" .. name, sys.O_RDONLY, 0)
  if fd == nil then return if unopened == sys.EINTR then nil else "" end end
  local text, _, unread = sys.read(fd, 4096)
  local _, _ = sys.close(fd)
  if text == nil and unread == sys.EINTR then return nil end
  return ((text or ""):gsub("\n$", ""))
end

--- Ends the connection `folder`, or the `connect` that another task waits for.
local function hang_up(folder: string)
  local ctl, _, _ = sys.open(folder .. "/ctl", sys.O_WRONLY, 0)
  if ctl == nil then return end
  local _, _ = sys.write(ctl, "hangup")
  local _, _ = sys.close(ctl)
end

--- A connection whose bytes go through its file `data`.
local class FileStream is Connection.Carrier
  fd: integer
  --- The folder of the connection.
  folder: string
  --- What it was connected to.
  where: string
  remote?: raw.Address
  at?: raw.Address
  mut open: boolean
  mut limit?: integer
  --- How many bytes were read. The program that serves `data` gives the bytes after these to the next read, also if it gave
  --- them to one that was given up.
  mut got: integer
  --- The turn of the one task that reads.
  reads: Poll.Lock
  --- How many writes are on their way.
  mut writing: integer
  --- Why a write failed. What was sent of it is not known, so no other can follow.
  mut write_failure?: Failure
  skip?: function(FileStream, n: integer): (true) | (nil, Failure)

  function set_timeout(self, timeout_ns: integer?)
    self.limit = timeout_ns
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local data: string? = nil
    local why: Failure? = nil
    local over = false
    local limit = self.limit
    if limit ~= nil and limit < READ_LEAST_NS then limit = READ_LEAST_NS end
    local joined, late = bounded(limit, function()
      local mine, ended = self.reads:acquire()
      if mine == nil then
        why = ended
        return
      end
      local _ <close> = Defer.new(function() self.reads:release() end)
      if not self.open then return end
      local part, refused, errno = sys.pread(self.fd, max_bytes or CHUNK, self.got)
      if part == nil then
        if self.open then why = failed("", refused, errno) end
        return
      end
      -- After the wait ended these are for the next read, which has the same offset.
      if over then return end
      self.got = self.got + #part
      data = part
    end)
    local part = data
    -- Bytes that came as the time ended are counted as read.
    if part ~= nil then
      if part == "" then return false end
      return part
    end
    if joined == nil then
      over = true
      return nil, late
    end
    return nil, why or Failure.closed("the connection is closed")
  end

  function write(self, data: string): (true) | (nil, Failure)
    if not self.open then return nil, Failure.closed("the connection is closed") end
    local before = self.write_failure
    if before ~= nil then return nil, before end
    local joined, late = bounded(self.limit, function()
      self.writing = self.writing + 1
      local _ <close> = Defer.new(function() self.writing = self.writing - 1 end)
      local at = 1
      while at <= #data do
        local sent, refused, errno = sys.write(self.fd, data, at)
        if sent == nil then
          self.write_failure = failed("", refused, errno)
          return
        end
        at = at + sent
      end
    end, function()
      -- It would hold the run for as long as the other end does not read.
      hang_up(self.folder)
    end)
    if joined == nil then self.write_failure = late end
    local why = self.write_failure
    if why ~= nil then return nil, why end
    return true
  end

  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    -- The close would wait for a write that the other end does not take.
    if self.writing > 0 then hang_up(self.folder) end
    -- A close tells of a write that was refused, as that write did.
    local _, _ = sys.close(self.fd)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return nil, Failure.of_errno(sys.ENOSYS, self.where .. ": the files of /net close both directions or neither")
  end

  function peer(self): (raw.Address) | (nil, Failure)
    local remote = self.remote
    if remote == nil then return nil, Failure.new(self.where .. " has no address here") end
    return remote
  end

  function address(self): (raw.Address) | (nil, Failure)
    local at = self.at
    if at == nil then return nil, Failure.new(self.where .. " has no address here") end
    return at
  end

  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new(self.where .. " has no user here")
  end

  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new(self.where .. " has no process here")
  end

  function gone(self): boolean
    if not self.open then return true end
    local status = word(self.folder, "status")
    return status ~= nil and status ~= "Established"
  end

  function wait_gone(self, timeout_ns?: integer): (true) | (nil, Failure)
    local deadline = Clock.deadline(timeout_ns)
    while not self:gone() do
      local left = Clock.left(deadline) or LOOK_NS
      if left <= 0 then return nil, Failure.timeout(self.where .. ": timed out") end
      local slept, why = Clock.sleep(math.min(left, LOOK_NS))
      if slept == nil then return nil, why end
    end
    return true
  end
end

--- Files that a killed task had open. The next dial closes them.
local left_open: mut {integer} = {}

--- Closes what killed tasks had open, by a task of its own.
local function close_left()
  if #left_open == 0 then return end
  local fds = left_open
  left_open = {}
  Poll.spawn(function()
    for _, fd in ipairs(fds) do
      local _, _ = sys.close(fd)
    end
  end)
end

--- An open file of `/net`, which is closed at the end of its block.
local class Held
  fd: integer
  mut open: boolean

  --- Closes it by a task of its own, as the close waits for the other program, and the dial need not.
  function close_later(self)
    self.open = false
    Poll.spawn(function() local _, _ = sys.close(self.fd) end)
  end

  function __close(self)
    -- In a task that is killed the close would hold the whole program, for another one that does not answer.
    if self.open and coroutine.isyieldable() then
      local _, _ = sys.close(self.fd)
    elseif self.open then
      left_open[#left_open + 1] = self.fd
    end
  end
end

--- Takes the one socket that comes over `channel`.
local function taken(channel: Connection.Conn): (raw.Socket) | (nil, Failure)
  while true do
    local errno, why = 0, ""
    -- It raises for a descriptor that this process keeps for itself.
    local ran, got = pcall(function(): {raw.Socket}?
      local sockets, trouble, number = raw.recvfds(channel.fd, 1)
      errno, why = number or 0, trouble or ""
      return sockets
    end)
    if not ran then return nil, Failure.new("the program that serves /net sent no socket") end
    if got ~= nil then return got[1]! end
    if errno ~= raw.EAGAIN then
      return nil, Failure.of_errno(errno, "the program that serves /net sent no socket: " .. why)
    end
    local ready, late = Poll.readable(channel.fd, FETCH_NS)
    if ready == nil then return nil, late end
  end
end

--- Returns the connection of `folder` over its own socket, or false if this program cannot have that.
local function by_socket(folder: string, connect: MountedNet.Connect): (Connection.Conn | false) | (nil, Failure)
  if Wasm.here then return false end
  local fd, _, _ = sys.open(folder .. "/socket", sys.O_RDONLY, 0)
  if fd == nil then return false end
  local file <close>: Held = { fd = fd, open = true }
  local text, _, _ = sys.read(fd, 4096)
  if text == nil then return false end
  local path, remote, at = text:match("^(.+) (%S+) (%S+)\n$")
  if path == nil then return false end
  -- On another computer there is no such socket.
  local channel, _ = connect({ kind = "unix", path = path }, { timeout_ns = FETCH_NS })
  if channel == nil then return false end
  local _closes <close> = channel
  local socket, why = taken(channel)
  if socket == nil then return nil, why end
  file:close_later()
  return Connection.passed(socket, address_of(remote!), address_of(at!), nil, nil, true)
end

--- Returns the connection of `folder` over its file `data`.
local function by_data(folder: string, where: string): (Connection.Conn) | (nil, Failure)
  local fd, why, errno = sys.open(folder .. "/data", sys.O_RDWR, 0)
  if fd == nil then return nil, failed("/net/tcp: ", why, errno) end
  local stream: FileStream = { fd = fd, folder = folder, where = where, remote = address_of(word(folder, "remote")),
    at = address_of(word(folder, "local")), open = true, limit = nil, got = 0, reads = Poll.lock("two reads of one connection outside a task"),
    writing = 0, write_failure = nil, skip = nil }
  return Connection.over(stream)
end

--- One connection that is being made, by a task that can go on after the dial gave up.
local record Attempt
  --- The folder of the connection, once there is one.
  mut folder: string
  mut given_up: boolean
  --- False if nothing serves `/net`.
  mut conn?: Connection.Conn | false
  mut why?: Failure
end

local function makes(attempt: Attempt, host: string, port: integer, connect: MountedNet.Connect)
  local ctl, unopened, open_errno = sys.open(CLONE, sys.O_RDWR, 0)
  if ctl == nil then
    if open_errno == sys.ENOENT or open_errno == sys.ENOTDIR then
      attempt.conn = false
    else
      attempt.why = failed(CLONE .. ": ", unopened, open_errno)
    end
    return
  end
  local file <close>: Held = { fd = ctl, open = true }
  local id, unread, read_errno = sys.read(ctl, 32)
  if id == nil then
    attempt.why = failed(CLONE .. ": ", unread, read_errno)
    return
  end
  attempt.folder = "/net/tcp/" .. id:gsub("%s+$", "")
  if attempt.given_up then return end
  local sent, refused, errno = sys.write(ctl, "connect " .. host .. "!" .. tostring(port))
  if sent == nil then
    attempt.why = failed("", refused, errno)
    return
  end
  local conn, why = by_socket(attempt.folder, connect)
  if conn == false then conn, why = by_data(attempt.folder, Ip.authority(host, port)) end
  if conn == nil then
    attempt.why = why
  elseif attempt.given_up then
    local _, _ = conn:close()
  else
    attempt.conn = conn
    -- The connection is a socket by now, or has another file open.
    file:close_later()
  end
end

--- Returns whether `host` is `localhost` or an address that is this computer's own, or its link's.
function MountedNet.is_own(host: string): boolean
  -- A zone, as in "fe80::1%eth0", names a link of this computer.
  local plain = Ip.unmap_text(HostName.bare((host:gsub("%%.*$", ""))))
  if Ip.address(plain) ~= nil then return Address.is_here(plain) end
  return HostName.under(plain, "localhost")
end

--- Connects to `host` at `port` in at most `within_ns`, nil for no limit. `timeout_ns` is that of each wait of the connection.
--- Returns false if nobody serves `/net/tcp/clone`.
function MountedNet.dial(connect: MountedNet.Connect, host: string, port: integer, within_ns?: integer, timeout_ns?: integer): (Connection.Conn | false) | (nil, Failure)
  local attempt: Attempt = { folder = "", given_up = false, conn = nil, why = nil }
  local late: Failure? = nil
  local inside = Poll.in_task()
  local grace = if inside then GRACE_NS else GRACE_OUTSIDE_NS end
  Poll.within(function()
    -- Outside a run the dial would wait for this.
    if inside then close_left() end
    local task = Poll.spawn(function() makes(attempt, host, port, connect) end)
    local settled = false
    -- Also if this task is killed as it waits.
    local _ <close> = Defer.new(function() attempt.given_up = not settled end)
    local joined, why = task:join(within_ns)
    settled = joined ~= nil
    if joined ~= nil then return end
    late = why
    -- The other program may still connect, which nobody waits for now. It may also answer nothing any more.
    Poll.spawn(function()
      local ends = Poll.spawn(function()
        if attempt.folder ~= "" then hang_up(attempt.folder) end
      end)
      local deadline = Clock.monotonic_ns() + grace
      local _, _ = ends:join(grace)
      local _, _ = task:join(Clock.left(deadline))
      ends:kill()
      task:kill()
    end)
  end)
  local conn = attempt.conn
  local unmade = late
  if unmade ~= nil then
    -- It was made as the wait ended.
    if conn ~= nil and conn ~= false then local _, _ = conn:close() end
    return nil, unmade
  end
  if conn == nil then return nil, attempt.why or Failure.new("no connection was made") end
  if conn ~= false then conn:set_timeout(timeout_ns) end
  return conn
end

return MountedNet
