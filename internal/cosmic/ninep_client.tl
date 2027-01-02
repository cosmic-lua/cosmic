--- Internal: a tree of files ([`./internal/cosmic/file_tree.tl`]) that another program serves at a socket in 9P2000.L
--- ([`./internal/cosmic/ninep.tl`], [`./internal/cosmic/ninep_server.tl`]).
---
--- Each process has one connection, made at its first question. Many tasks can ask at the same time: each request has a
--- tag, and one of the tasks that wait reads for all of them. A task that waits lets the others run. Outside a task, the
--- call holds the thread, as a system call does.
---
--- The requests that a call needs are sent together. The server must begin the requests on one fid in their order, as
--- [`./internal/cosmic/ninep_server.tl`] does.
--- TODO: send one request at a time to a server that may begin them in another order, once a disk or a computer is
--- mounted that another program than cosmic serves.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local FileTree = require("internal.cosmic.file_tree")
local type Net = require("cosmic.net")
local Mounts = require("internal.cosmic.mounts")
local ninep = require("internal.cosmic.ninep")
local type ninep_server = require("internal.cosmic.ninep_server")
local Poll = require("cosmic.poll")
local Socket = require("internal.cosmic.socket")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local type WebSocket = require("cosmic.http.websocket")
local Waits = require("internal.cosmic.waits")
local Wasm = require("internal.cosmic.wasm")

local type Message = ninep.Message
local type Wire = ninep.Wire

--- The words of a question that did not reach the server, as it has ended, and of one that it may have done: the connection
--- ended before the answer. Their errnos are ECONNREFUSED and ECONNRESET, so that a caller can tell them apart. A server
--- that ended since the last question is only found by the next one. [`Client.walked_again`] asks that one again if it changes
--- nothing; any other has the second.
local GONE <const>, LOST <const> = "the program that serves these files has ended", "the program that serves these files ended before it answered"

--- The words of a question that must wait for the one before it, from code that cannot wait as a task does.
local BUSY <const> = "a file that another program serves cannot be used here while a task sends to it"

--- The words of a question on a connection that another task reads, from code that cannot wait as a task does.
local ONLY_TASKS <const> = "the files of this connection can be used only by a task of Poll.run, and not in a coroutine of its own"

--- The maximum number of bytes that an open asks for with [`ninep.BEGINNING`].
local AHEAD <const> = 64 * 1024

--- One of cosmic's servers puts as many entries in each Rreaddir as fit. So one with this much room left has the last:
--- an entry has at most 279 bytes.
local ROOM <const> = 4096

--- How many reads for the parts of one long read are sent together.
local TOGETHER <const> = 8

--- The most that one read takes from the connection. [`sys.read`] gives no more of one at once: for a larger count it only
--- asks first whether the descriptor is a file.
local CHUNK <const> = 64 * 1024

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- Whether a wait parks the calling task. It does not in a coroutine that a task made, in a task that is killed, or
--- outside a run.
local function parks(): boolean
  local asked = Waits.parks
  return asked ~= nil and asked()
end

--- Runs `does`, which a cancel of the calling task does not end: a change goes to the server as one to a disk does.
local function wholly(does: function())
  if parks() then
    Poll.shielded(does)
  else
    does()
  end
end

--- Whether the calling task was cancelled before this. What it does then is to put its things away, which goes to its end.
local function is_cancelled(): boolean
  local asked = Waits.cancelled
  return asked ~= nil and asked()
end

--- Runs `does`, which asks a program for a change that it can take long to make. A cancel ends the wait for that, but not if the
--- task was cancelled before.
local function patiently(does: function())
  if is_cancelled() then
    wholly(does)
  else
    does()
  end
end

--- Whether a refused connect says only that the queue of the process `server` is full, as macOS has it. Elsewhere it says
--- that nobody listens. Nothing tells the two apart where `server` is 0, a process that is not known.
local function is_busy(server: integer): boolean
  if server == 0 or Wasm.here or not require("cosmic.sandbox").on_macos() then return false end
  local alive, _, errno = sys.kill(server, 0)
  return alive or errno ~= sys.ESRCH
end

--- The bytes of a socket, of a WebSocket that a browser has, or of a connection through a proxy's TLS.
local class Plain is Wire
  conn: Net.Conn
  fd: integer
  carried: boolean

  function take(self): string | false
    -- Over TLS, its own or that of a proxy, the descriptor has the records.
    if self.conn.session ~= nil or self.conn.fd < 0 then return Connection.take(self.conn) end
    local data, _, errno = sys.read(self.fd, CHUNK)
    if data ~= nil then return if data == "" then false else data end end
    return if errno == sys.EAGAIN or errno == sys.EINTR then "" else false end
  end

  function write(self, data: string): (true) | (nil, Failure)
    return self.conn:write(data)
  end

  function close(self)
    local _, _ = self.conn:close()
  end
end

--- Returns the bytes of `conn`. Returns nil and a [`Failure`], and closes `conn`, if it has no descriptor.
local function plain(conn: Net.Conn): (Wire) | (nil, Failure)
  -- In a web page, `conn` has the descriptor itself.
  local fd = if conn.fd >= 0 then conn.fd else Connection.descriptor(conn) end
  if fd == nil then
    local _, _ = conn:close()
    -- TODO: take the bytes as [`piped`] does, once the task of a mount does not hold its run open.
    return nil, Failure.new("files cannot be mounted over a connection that another computer makes with its /net")
  end
  local wire: Plain = { conn = conn, fd = fd, carried = false }
  return wire
end

--- The bytes of a connection that may have no descriptor, as one of a tailnet: a task puts what comes into a pipe.
local class Piped is Wire
  conn: ninep_server.Both
  fd: integer
  carried: boolean
  carrying: Poll.Task

  function take(self): string | false
    local data, _, errno = sys.read(self.fd, CHUNK)
    if data ~= nil then return if data == "" then false else data end end
    return if errno == sys.EAGAIN or errno == sys.EINTR then "" else false end
  end

  function write(self, data: string): (true) | (nil, Failure)
    return self.conn:write(data)
  end

  function close(self)
    self.carrying:cancel()
    Poll.closing(self.fd)
    local _, _ = sys.close(self.fd)
    -- A close over TLS would wait until the other end takes what was sent.
    local _, _ = self.conn:abort()
  end
end

local function piped(conn: ninep_server.Both): (Wire) | (nil, string, integer)
  if not parks() then
    local _, _ = conn:abort()
    return nil, ONLY_TASKS, 0
  end
  local ends, why, errno = sys.pipe()
  if ends == nil then
    local _, _ = conn:abort()
    return nil, why, errno
  end
  for _, fd in ipairs({ ends.reader, ends.writer }) do
    assert(sys.set_nonblocking(fd, true))
  end
  local wire: Piped = { conn = conn, fd = ends.reader, carried = true, carrying = Poll.spawn(function()
    local into = Stream.to_fd(ends.writer, { nonblocking = true })
    local _ <close> = Defer.new(function()
      Poll.closing(ends.writer)
      local _, _ = sys.close(ends.writer)
    end)
    while true do
      local data = conn:read()
      if data == nil or data == false or into:write(data) == nil then return end
    end
  end) }
  return wire
end

--- Connects to the process `server`, and waits while more programs ask than its queue holds.
local function connected(address: Net.Address | string, server: integer): (Wire) | (nil, string, integer)
  if address is string then
    local wire: Wire? = nil
    local failed: Failure? = nil
    -- Loaded here, as below.
    local Pages = require("internal.cosmic.page_stream")
    if address:lower():find("tcp://", 1, true) == 1 then
      local host, port = require("internal.cosmic.ninep_address").tcp(address)
      if host == nil then return nil, port, 0 end
      local conn, why = require("cosmic.net").dial(host, port, { connect_ns = Clock.seconds(30) })
      if conn ~= nil then wire, failed = plain(conn) else failed = why end
    elseif Pages.browser then
      local conn, why = Pages.connect(address, Clock.seconds(30))
      if conn ~= nil then wire, failed = plain(conn) else failed = why end
    else
      local socket, why = require("internal.cosmic.ninep_websocket").connect(address)
      if socket ~= nil then
        local its = require("internal.cosmic.ninep_websocket").client(socket)
        if its ~= nil then return its end
        -- The task that [`piped`] needs would keep the run of whoever asks first.
        local _, _ = socket.conn:abort()
        return nil, "a connection to this URL is no socket here: open one and call Directory.mount_websocket", 0
      end
      failed = why
    end
    if wire ~= nil then return wire end
    local why = failed!
    if why.kind == "cancelled" then return nil, refused(sys.EINTR) end
    -- With an errno the words would be lost, such as the status that a server answered with.
    return nil, why.message, if why.errno == sys.EMFILE then why.errno else 0 end
  end
  -- Loaded at the first question: a program that starts another may never ask one.
  local Connects = require("cosmic.net")
  local path = address.path
  if path ~= nil then
    -- A program finds a socket by its own names, and this is the system's.
    address = { ...address, path = Mounts.first(path) }
  end
  while true do
    local conn, why = Connects.connect(address)
    if conn ~= nil then return plain(conn)! end
    if why.kind == "cancelled" then return nil, refused(sys.EINTR) end
    if why.errno == sys.EMFILE then return nil, why.message, why.errno end
    if why.errno ~= sys.EAGAIN and (why.errno ~= sys.ECONNREFUSED or not is_busy(server)) then
      return nil, GONE, sys.ECONNREFUSED
    end
    if Clock.sleep(Clock.ms(10)) == nil then return nil, refused(sys.EINTR) end
  end
end

--- A fid that a later request closes, whether all is there that was written to it, and what is still to be written first.
local record Late
  fid: integer
  keeps: boolean
  data: string
  at: integer
end

local function writes(fid: integer, at: integer, data: string): function(tag: integer): string
  return function(tag: integer): string
    return ninep.encode(ninep.Twrite, tag, { fid, at, data })
  end
end

--- Makes the message that says, before the close of `fid`, that what was written to it is a part. 9P has no word for that:
--- it is a write of nothing at an offset that no file has, which any server refuses and which changes nothing.
local function part_of(fid: integer): function(tag: integer): string
  return writes(fid, -1, "")
end

--- A request that was sent.
local record Slot
  mut tag: integer
  mut reply?: Message
  --- Why it is not sent.
  mut unsent?: string
  --- Where the task that needs the reply waits, while another reads.
  mut waiting?: Poll.Notifier
  --- What to do as the reply comes, where nobody waits for it.
  mut after?: function()
end

local function new_slot(): Slot
  return { tag = ninep.NOTAG, reply = nil, unsent = BUSY, waiting = nil, after = nil }
end

--- A connection to the server.
local class Session
  wire: Wire
  pid: integer
  frames: ninep.Frames
  mut msize: integer
  --- Whether the server is one of cosmic's ([`ninep.WORDED`]).
  mut worded: boolean
  --- Whether the root was a directory when it was attached, and not a file that is mounted alone.
  mut root_is_dir: boolean
  slots: mut {integer: Slot}
  --- The tags and fids that were given back, and the last new ones.
  free_tags: mut {integer}
  mut last_tag: integer
  free_fids: mut {integer}
  mut last_fid: integer
  --- The fids that the next request closes. The server has nothing to do for these, so no message is sent for them alone.
  mut late: mut {Late}
  --- Whether one of the tasks that wait is reading.
  mut reading: boolean
  --- The right to write, and how many tasks have it or wait for it.
  turn: Poll.Lock
  mut sending: integer
  --- Whether a fid of `late` must be closed as soon as that is over: the server waits for it.
  mut overdue: boolean
  mut gone: boolean

  function new_fid(self): integer
    local fid = table.remove(self.free_fids)
    if fid ~= nil then return fid end
    self.last_fid = self.last_fid + 1
    return self.last_fid
  end

  function free_fid(self, fid: integer)
    self.free_fids[#self.free_fids + 1] = fid
  end

  --- Ends the connection, and each wait for a reply.
  function drop(self)
    if self.gone then return end
    self.gone = true
    -- Who reads is still parked on the descriptor, where another task or this one found the end.
    if self.reading then Poll.answer(self.wire.fd, sys.POLLIN) end
    for _, slot in pairs(self.slots) do
      local waiting = slot.waiting
      if waiting ~= nil then waiting:notify_all() end
    end
    if self.pid == sys.getpid() then self.wire:close() end
  end

  --- Gives `slot` a tag, under which its reply comes.
  function place(self, slot: Slot)
    local tag = table.remove(self.free_tags)
    if tag == nil then
      self.last_tag = self.last_tag + 1
      tag = self.last_tag
    end
    slot.tag, slot.unsent = tag, nil
    self.slots[tag] = slot
  end

  --- Lets go of the tag of `slot`.
  function forget(self, slot: Slot)
    if self.slots[slot.tag] ~= slot then return end
    self.slots[slot.tag] = nil
    self.free_tags[#self.free_tags + 1] = slot.tag
  end

  --- Sends the messages that `makes` make for new tags, together, and returns where their replies come.
  function send(self, ...: function(tag: integer): string): {Slot}
    local makes = { ... }
    local slots: mut {Slot} = {}
    for _ = 1, #makes do
      local slot = new_slot()
      slots[#slots + 1] = slot
    end
    wholly(function()
      if self.wire.carried and not parks() then
        for _, slot in ipairs(slots) do
          slot.unsent = ONLY_TASKS
        end
        return
      end
      -- A task that is killed closes its files too, and may not wait.
      if self.sending > 0 and not parks() then return end
      self.sending = self.sending + 1
      local _ <close> = Defer.new(function() self.sending = self.sending - 1 end)
      if self.turn:acquire() == nil then return end
      if self.gone then
        self.turn:release()
        for _, slot in ipairs(slots) do
          slot.unsent = GONE
        end
        return
      end
      local whole = false
      local _ <close> = Defer.new(function()
        -- After a part of a message, nothing more can be said. A kill ends the task there.
        if not whole then self:drop() end
        self.turn:release()
      end)
      local frames: mut {string} = {}
      local late = self.late
      self.late, self.overdue = {}, false
      for _, one in ipairs(late) do
        local fid = one.fid
        if one.data ~= "" or not one.keeps then
          local before = new_slot()
          self:place(before)
          frames[#frames + 1] = (if one.keeps then writes(fid, one.at, one.data) else part_of(fid) end)(before.tag)
        end
        local slot = new_slot()
        self:place(slot)
        slot.after = function() self:free_fid(fid) end
        frames[#frames + 1] = ninep.encode(ninep.Tclunk, slot.tag, { fid })
      end
      for i, make in ipairs(makes) do
        local slot = slots[i]!
        self:place(slot)
        frames[#frames + 1] = make(slot.tag)
      end
      whole = self.wire:write(table.concat(frames)) ~= nil
    end)
    -- Once the connection is gone, `send` returns before it clears `overdue`, so this would call itself without end.
    if self.overdue and not self.gone and self.sending == 0 and (parks() or not self.wire.carried) then
      local _ = self:send()
    end
    return slots
  end

  --- Takes what has come, and waits for nothing.
  function drain(self)
    while not self.gone do
      local data = self.wire:take()
      if data == "" then return end
      if data == false then
        self:drop()
      else
        self:deliver(data)
      end
    end
  end

  --- Gives each message in `data` to who waits for it.
  function deliver(self, data: string)
    self.frames:feed(data)
    while true do
      local message = self.frames:next(ninep.MSIZE)
      if message == false then return end
      local slot = if message ~= nil then self.slots[message.tag] else nil end
      if message == nil or slot == nil then
        self:drop()
        return
      end
      self:forget(slot)
      slot.reply = message
      local waiting, after = slot.waiting, slot.after
      if waiting ~= nil then waiting:notify_all() end
      if after ~= nil then after() end
    end
  end

  --- Reads once, after a wait where there is nothing. Returns false if the calling task is cancelled.
  function receive(self): boolean
    local data = self.wire:take()
    if data == false then
      self:drop()
      return true
    end
    if data ~= "" then
      self:deliver(data)
      return true
    end
    if not parks() then
      local _, _ = sys.poll({ self.wire.fd }, { sys.POLLIN }, -1)
      return true
    end
    local ready, _ = assert(Waits.owned)(self.wire.fd, sys.POLLIN, nil)
    return ready
  end

  --- Has another task that waits read in place of this one.
  function hand_on(self)
    for _, slot in pairs(self.slots) do
      local waiting = slot.waiting
      if waiting ~= nil and waiting:waiting() > 0 then
        waiting:notify_all()
        return
      end
    end
  end

  --- Waits for the reply in `slot`. Returns false if the calling task is cancelled first.
  function wait(self, slot: Slot): boolean
    if slot.reply ~= nil or slot.unsent ~= nil or self.gone then return true end
    local its_turn = false
    local _ <close> = Defer.new(function()
      if its_turn then self.reading = false end
      if not self.reading then self:hand_on() end
    end)
    while slot.reply == nil and not self.gone do
      if not parks() then
        local _ = self:receive()
        -- The task that reads may have its reply now, and still waits for the descriptor.
        if self.reading and not self.gone then Poll.answer(self.wire.fd, sys.POLLIN) end
      elseif self.reading and not its_turn then
        local waiting = slot.waiting or Poll.notifier()
        slot.waiting = waiting
        if waiting:wait() == nil then return false end
      else
        self.reading, its_turn = true, true
        if not self:receive() then return false end
      end
    end
    return true
  end

  --- Gives up on the replies to `slots` that did not come yet.
  function abandon(self, slots: {Slot})
    for _, slot in ipairs(slots) do
      if slot.reply == nil and slot.unsent == nil and not self.gone then
        slot.waiting = nil
        local flush = self:send(function(tag: integer): string
          return ninep.encode(ninep.Tflush, tag, { slot.tag })
        end)[1]!
        flush.after = function() self:forget(slot) end
      end
    end
  end

  --- Closes `fid`, and waits for nothing.
  function clunk(self, fid: integer, keeps: boolean)
    if self.gone then return end
    local function clunk(tag: integer): string
      return ninep.encode(ninep.Tclunk, tag, { fid })
    end
    local slots = if keeps then self:send(clunk) else self:send(part_of(fid), clunk) end
    local slot = slots[#slots]!
    if slot.unsent ~= nil then
      self.overdue = true
      self:clunk_later(fid, keeps)
    else
      self:free_after(slot, fid)
    end
  end

  --- Closes `fid`, which no function of the server waits for, with the next request. `keeps` is false if what was
  --- written to it is a part. `data` is written at `at` before.
  function clunk_later(self, fid: integer, keeps: boolean, data?: string, at?: integer)
    self.late[#self.late + 1] = { fid = fid, keeps = keeps, data = data or "", at = at or 0 }
  end

  --- Has `fid` free once the reply to its clunk, in `slot`, is there.
  function free_after(self, slot: Slot, fid: integer)
    if slot.reply ~= nil then
      self:free_fid(fid)
    else
      slot.after = function() self:free_fid(fid) end
    end
  end

  --- Waits for the replies to all of `slots`. Returns the last one, or the first refusal. If the wait ends early, the server
  --- is told to give the requests up, but for `changes`: one that was sent is to be done.
  function all(self, slots: {Slot}, changes?: boolean): (Message) | (nil, string, integer)
    local over = false
    -- A cancel ends the wait, and a kill ends the task.
    local _ <close> = Defer.new(function()
      if not over and changes ~= true then self:abandon(slots) end
    end)
    for _, slot in ipairs(slots) do
      if not self:wait(slot) then return nil, refused(sys.EINTR) end
      local reply = slot.reply
      if reply == nil then
        over = true
        local unsent = slot.unsent
        if unsent == nil then return nil, LOST, sys.ECONNRESET end
        return nil, unsent, if unsent == GONE then sys.ECONNREFUSED else 0 end
      end
      if reply.type == ninep.Rerror then
        over = true
        local errno = reply:int(2)
        return nil, reply:str(1), if errno == 0 then 0 else ninep.from_linux(errno) end
      elseif reply.type == ninep.Rlerror then
        over = true
        return nil, refused(ninep.from_linux(reply:int(1)))
      end
    end
    over = true
    return slots[#slots]!.reply!
  end
end

--- Returns a connection by `wire` on which nothing is asked yet.
local function session_on(wire: Wire): Session
  return {
    wire = wire, pid = sys.getpid(), frames = ninep.frames(), msize = ninep.LEAST, worded = false, root_is_dir = true, slots = {}, free_tags = {}, last_tag = 0,
    free_fids = {}, last_fid = 0, late = {}, reading = false, gone = false,
    turn = Poll.lock(BUSY), sending = 0, overdue = false,
  }
end

--- Where the names of `path` begin and end in walks of [`ninep.WALKS`] names; one of no name for the root.
local function walks_of(path: string): {{string}}
  local walks: mut {mut {string}} = { {} }
  for name in path:gmatch("[^/]+") do
    if #walks[#walks]! == ninep.WALKS then walks[#walks + 1] = {} end
    local last = walks[#walks]!
    last[#last + 1] = name
  end
  return walks
end

--- Returns whether an Rgetattr is of a file or folder of a disk.
local function is_on_disk(attr: Message): boolean
  return attr:int(21) == ninep.ON_DISK or attr:int(21) == ninep.UNTOLD
end

local function look_of(attr: Message): FileTree.Look
  local mode = attr:int(5)
  local kind = mode & ninep.S_IFMT
  return {
    kind = if kind == ninep.S_IFDIR then "dir" elseif kind == ninep.S_IFLNK then "link" else "file" end,
    mode = mode & 0xfff,
    -- A server can send 64 bits of any kind, and no size is below 0.
    size = math.max(attr:int(10), 0),
    steady = attr:int(3) ~= 0,
    modified = FileTree.time(attr:int(15), attr:int(16)),
    changed = FileTree.time(attr:int(17), attr:int(18)),
    id = attr:int(4),
    nameless = attr:int(8) == 0,
    on_disk = is_on_disk(attr), untold = attr:int(21) == ninep.UNTOLD,
  }
end

--- Whether `name`, which a server sent, names a file in its directory. Who uses it joins it to a path, so one such as "../x"
--- would lead out of the mount.
local function is_part(name: string): boolean
  return name ~= "" and name ~= "." and name ~= ".." and name:find("[/\0]") == nil
end

--- Whether an Rgetattr of one of cosmic's servers says that the file is steady.
local function is_steady(attr: Message): boolean
  return attr:int(21) == ninep.STEADY
end

--- Returns a Tsetattr of what is given: the permission bits, and when the file changed last.
local function sets(tag: integer, fid: integer, mode: integer?, modified: integer?): string
  local what = (if mode ~= nil then ninep.SET_MODE else 0 end) |
    (if modified ~= nil then ninep.SET_MTIME | ninep.SET_MTIME_GIVEN else 0 end)
  local at = modified or 0
  return ninep.encode(ninep.Tsetattr, tag, { fid, what, mode or 0, 0, 0, 0, 0, 0, at // 1000000000, at % 1000000000 })
end

--- An open file of a session.
local class Remote is FileTree.Lockable
  is_dir: boolean
  --- Whether it changes only by who has it open ([`FileTree.Look`]).
  steady: boolean
  --- Whether it is of a disk. Then others change it too, so that nothing of it is kept here, and each write is done once it is
  --- answered. A disk can have files of a service among its own, which are not.
  on_disk: boolean
  session: Session
  fid: integer
  number: integer
  --- This file itself, on a disk.
  mut locks?: FileTree.Lockable
  mut known?: FileTree.Look
  --- Bytes of the file that came before they were asked for, and where they begin; nil once they may have changed.
  mut ahead?: string
  mut ahead_at: integer
  --- Where the last read of a steady file ended.
  mut upto: integer
  --- Whether something was written, whose refusal the close can still tell.
  mut wrote: boolean
  --- Whether writes can wait here: the server gives the file to its program only at a Tfsync or the close.
  gathers: boolean
  --- Those that are kept, one after another in the file, where they begin, and how many bytes they are.
  mut kept: mut {string}
  mut kept_at: integer
  mut kept_size: integer
  --- Why the server refused one of those, which the close tells too: the call that heard of it may not be a write.
  mut lost?: {why: string, errno: integer}
  --- Whether the wait for a change was given up, so that the program that serves the file can still be busy with it.
  mut left: boolean
  --- Whether the task was cancelled while this was written, so that the close waits for nothing.
  mut hurries: boolean
  --- How many changes were made here. What was asked for before one of them may be old.
  mut changes: integer

  function ask(self, make: function(tag: integer): string, changes?: boolean): (Message) | (nil, string, integer)
    if self.session.gone then return nil, GONE, sys.ECONNREFUSED end
    return self.session:all(self.session:send(make), changes)
  end

  function look(self): (FileTree.Look) | (nil, string, integer)
    local handed, hand_why, hand_errno = self:hand_over()
    if not handed then return nil, hand_why, hand_errno end
    local known = self.known
    if known ~= nil and known.steady then return known end
    local changes = self.changes
    local attr, why, errno = self:ask(function(tag: integer): string
      return ninep.encode(ninep.Tgetattr, tag, { self.fid, ninep.GETATTR_BASIC })
    end)
    if attr == nil then return nil, why, errno end
    local look = look_of(attr)
    if changes == self.changes then self.known = look end
    return look
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    local handed, hand_why, hand_errno = self:hand_over()
    if not handed then return nil, hand_why, hand_errno end
    local known, ahead = self.known, self.ahead
    if ahead ~= nil and at >= self.ahead_at and at < self.ahead_at + #ahead then
      local got = ahead:sub(at - self.ahead_at + 1, at - self.ahead_at + count)
      self.upto = at + #got
      return got
    end
    if self.on_disk then return self:parts(at, count) end
    if not self.steady then
      -- It gives what it has, and a read for more could wait.
      local reply, why, errno = self:ask(function(tag: integer): string
        return ninep.encode(ninep.Tread, tag, { self.fid, at, math.min(count, self.session.msize - ninep.HEAD) })
      end)
      if reply == nil then return nil, why, errno end
      return reply:str(1)
    end
    -- Who reads on from where the last read ended gets as much again as it has read, so that a long file takes few waits.
    local more = if at == self.upto then math.min(at, self.session.msize - ninep.HEAD) else 0 end
    local changes = self.changes
    local data, why, errno = self:parts(at, math.min(math.max(count, more), if known ~= nil then known.size - at else math.maxinteger end))
    if data == nil then return nil, why, errno end
    if #data <= count then
      self.upto = at + #data
      return data
    end
    self.upto = at + count
    if changes == self.changes then self.ahead, self.ahead_at = data, at end
    return data:sub(1, count)
  end

  --- Returns `count` bytes of a file whose reads never wait from `at` on, or those before the first that cannot be read.
  function parts(self, at: integer, count: integer): (string) | (nil, string, integer)
    local most = self.session.msize - ninep.HEAD
    local parts: mut {string} = {}
    local from, ends = at, at + math.min(count, math.maxinteger - at)
    local together = TOGETHER
    while from < ends do
      if self.session.gone then
        if #parts > 0 then break end
        return nil, GONE, sys.ECONNREFUSED
      end
      local makes: mut {function(tag: integer): string} = {}
      for start = from, from + math.min(ends - from, together * most) - 1, most do
        makes[#makes + 1] = function(tag: integer): string
          return ninep.encode(ninep.Tread, tag, { self.fid, start, math.min(most, ends - start) })
        end
      end
      local slots = self.session:send(table.unpack(makes))
      local last, why, errno = self.session:all(slots)
      -- What came is not lost: the next read fails.
      local over = last == nil
      for _, slot in ipairs(slots) do
        local reply = slot.reply
        if reply == nil or reply.type ~= ninep.Rread then break end
        local got = reply:str(1)
        local wanted = math.min(most, ends - from)
        parts[#parts + 1] = got
        from = from + #got
        if #got < wanted then
          -- Another server than cosmic's can give less than there is. It is then asked for one part at a time.
          together = 1
          over = over or got == "" or self.session.worded
          break
        end
      end
      if last == nil and #parts == 0 then return nil, why!, errno! end
      if over then break end
    end
    return if #parts == 1 then parts[1]! else table.concat(parts) end
  end

  --- Lets go of what is known of the bytes.
  function changed(self)
    self.known, self.ahead = nil, nil
    self.changes = self.changes + 1
  end

  --- Asks for a change, which goes on where the calling task is cancelled. The wait for it goes on too, but not if `runs`:
  --- then a program does something before it answers, which can take long. Nobody knows after EINTR whether it was done.
  function change(self, make: function(tag: integer): string, runs?: boolean): (true) | (false, string, integer)
    self:changed()
    local reply, why, errno: Message?, string?, integer? = nil, nil, nil
    local function asks() reply, why, errno = self:ask(make, true) end
    if runs == true then
      patiently(asks)
      if reply == nil and errno == sys.EINTR then self.left = true end
    else
      wholly(asks)
    end
    if reply == nil then return false, why!, errno! end
    return true
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    local most = self.session.msize - ninep.HEAD
    if not self.gathers or #data > most then
      local done, why, errno = self:hand_over()
      if not done then return false, why, errno end
      return self:write_now(at, data)
    end
    -- Another task can write while this one hands over.
    while #self.kept > 0 and (at ~= self.kept_at + self.kept_size or self.kept_size + #data > most) do
      local done, why, errno = self:hand_over()
      if not done then return false, why, errno end
    end
    if #self.kept == 0 then self.kept_at = at end
    self.kept[#self.kept + 1] = data
    self.kept_size = self.kept_size + #data
    self:changed()
    return true
  end

  --- Takes what is kept, as one text, and where it begins.
  function take_kept(self): (string, integer)
    local data = table.concat(self.kept)
    self.kept, self.kept_size = {}, 0
    return data, if data == "" then 0 else self.kept_at end
  end

  --- Makes the write of what is kept. It is taken only here, as the message goes: until then another task can add to it, and
  --- it stays if the message cannot be sent.
  function kept_write(self, tag: integer): string
    local data, at = self:take_kept()
    self.wrote = true
    return writes(self.fid, at, data)(tag)
  end

  --- Sends what is kept.
  function hand_over(self): (true) | (false, string, integer)
    if #self.kept == 0 then return true end
    local before, sent = self.wrote, false
    local done, why, errno = self:change(function(tag: integer): string
      sent = true
      return self:kept_write(tag)
    end)
    if done then return true end
    if before and self.session.gone then why, errno = LOST, sys.ECONNRESET end
    if sent then self.lost = self.lost or { why = why, errno = errno } end
    return false, why, errno
  end

  function write_now(self, at: integer, data: string): (true) | (false, string, integer)
    local before = self.wrote
    self.wrote = true
    local most = self.session.msize - ninep.HEAD
    local from = 1
    repeat
      local piece = if from == 1 and #data <= most then data else data:sub(from, from + most - 1) end
      local done, why, errno = self:change(writes(self.fid, at + from - 1, piece), not self.on_disk and not self.gathers)
      if not done then
        -- What was written before this piece is done.
        if (before or from > 1) and self.session.gone then
          return false, LOST, sys.ECONNRESET
        end
        return false, why, errno
      end
      from = from + #piece
    until from > #data
    return true
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    local handed, hand_why, hand_errno = self:hand_over()
    if not handed then return false, hand_why, hand_errno end
    self.wrote = true
    return self:change(function(tag: integer): string
      return ninep.encode(ninep.Tsetattr, tag, { self.fid, ninep.SET_SIZE, 0, 0, 0, size, 0, 0, 0, 0 })
    end)
  end

  function set(self, mode: integer?, modified: integer?): (true) | (false, string, integer)
    return self:change(function(tag: integer): string return sets(tag, self.fid, mode, modified) end)
  end

  function where(self): (string) | (nil, string, integer)
    local reply, why, errno = self:ask(function(tag: integer): string
      return ninep.encode(ninep.Treadlink, tag, { self.fid })
    end)
    if reply == nil then return nil, why, errno end
    local path = reply:str(1)
    for name in path:gmatch("[^/]+") do
      if not is_part(name) then path = "" end
    end
    if path:sub(1, 1) ~= "/" then return nil, "the server did not answer with a path", 0 end
    return path
  end

  --- Asks for the lock `range`, which a cancel does not end: nobody would know then who has it.
  function lock_range(self, range: ninep.Range): (boolean) | (nil, string, integer)
    local reply, why, errno: Message?, string?, integer? = nil, nil, nil
    wholly(function()
      reply, why, errno = self:ask(function(tag: integer): string
        return ninep.encode(ninep.Tlock, tag, { self.fid, range.kind, 0, range.start, range.length, self.session.pid, "" })
      end, true)
    end)
    if reply == nil then return nil, why!, errno! end
    return reply!:int(1) == ninep.LOCK_DONE
  end

  function lock(self, how: string): (boolean) | (nil, string, integer)
    local kind = if how == "shared" then ninep.LOCK_SHARED elseif how == "exclusive" then ninep.LOCK_EXCLUSIVE else ninep.LOCK_NONE end
    return self:lock_range({ kind = kind, start = 0, length = 0 })
  end

  function lock_database(self, level: integer): (boolean) | (nil, string, integer)
    return self:lock_range(ninep.DATABASE[level]!)
  end

  function lock_log(self, part: integer, takes: boolean): (boolean) | (nil, string, integer)
    return self:lock_range({ kind = if takes then ninep.LOCK_EXCLUSIVE else ninep.LOCK_NONE end, start = ninep.LOG + part, length = 1 })
  end

  function reserved(self): (boolean) | (nil, string, integer)
    local range = ninep.DATABASE[2]!
    local reply, why, errno = self:ask(function(tag: integer): string
      return ninep.encode(ninep.Tgetlock, tag, { self.fid, range.kind, range.start, range.length, self.session.pid, "" })
    end)
    if reply == nil then return nil, why, errno end
    return reply:int(1) ~= ninep.LOCK_NONE
  end

  function sync(self): (true) | (false, string, integer)
    local handed, hand_why, hand_errno = self:hand_over()
    if not handed then return false, hand_why, hand_errno end
    local lost = self.lost
    if lost ~= nil then return false, lost.why, lost.errno end
    return self:change(function(tag: integer): string
      return ninep.encode(ninep.Tfsync, tag, { self.fid })
    end, not self.on_disk)
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    local lost = self.lost
    local whole = keeps and lost == nil
    if not whole and #self.kept > 0 then
      self.kept, self.kept_size, self.wrote = {}, 0, true
    end
    if self.on_disk or (not self.wrote and #self.kept == 0) then
      local known = self.known
      if known ~= nil and known.steady then
        self.session:clunk_later(self.fid, true)
      else
        self.session:clunk(self.fid, true)
      end
      return true
    end
    -- What was written may be done, also if this question is not sent.
    if self.session.gone then return false, LOST, sys.ECONNRESET end
    if self.left then
      -- Who was told so is not to wait here.
      self.session:clunk(self.fid, whole)
      return true
    end
    local reply, why, errno: Message?, string?, integer? = nil, nil, nil
    local function closes()
      local function clunk(tag: integer): string
        return ninep.encode(ninep.Tclunk, tag, { self.fid })
      end
      local first = if not whole then part_of(self.fid)
        elseif #self.kept > 0 then function(tag: integer): string return self:kept_write(tag) end
        else nil end
      local slots = if first ~= nil then self.session:send(first, clunk) else self.session:send(clunk) end
      local slot = slots[#slots]!
      if slot.unsent == nil then self.session:free_after(slot, self.fid) end
      -- If the server refuses the write, it does not save the file without it.
      reply, why, errno = self.session:all(if whole then slots else { slot } end, true)
      if slot.unsent ~= nil then
        self.session.overdue = true
        local data, at = self:take_kept()
        self.session:clunk_later(self.fid, whole, data, at)
      end
    end
    -- The program can be busy with what was written, as in `change`.
    if self.hurries then closes() else patiently(closes) end
    if lost ~= nil then return false, lost.why, lost.errno end
    if reply == nil then
      if self.session.gone then return false, LOST, sys.ECONNRESET end
      return false, why!, errno!
    end
    return true
  end
end

local function asks(tag: integer, fid: integer): string
  return ninep.encode(ninep.Tgetattr, tag, { fid, ninep.GETATTR_BASIC })
end

--- Returns Linux's flags for `how`.
local function flags_of(how: FileTree.How): integer
  return (if not how.writes then 0 elseif how.reads then ninep.O_RDWR else ninep.O_WRONLY end) |
    (if how.appends then ninep.O_APPEND else 0 end) | (if how.empties then ninep.O_TRUNC else 0 end)
end

local function ahead_of(session: Session): integer
  return math.min(AHEAD, session.msize - ninep.HEAD)
end

local function asks_news(tag: integer): string
  return ninep.encode(ninep.Tnews, tag, { 0 })
end

--- A connection on which one question waits for the next change.
local class News is FileTree.News
  fd: integer
  session: Session
  mut slot: Slot

  function take(self): (boolean) | (nil, string, integer)
    self.session:drain()
    if self.session.gone then return nil, LOST, sys.ECONNRESET end
    local reply = self.slot.reply
    if reply == nil then return false end
    if reply.type ~= ninep.Rnews then return nil, refused(sys.EOPNOTSUPP) end
    self.slot = self.session:send(asks_news)[1]!
    if self.session.gone then return nil, LOST, sys.ECONNRESET end
    return true
  end

  function close(self)
    self.session:drop()
  end
end

--- The maximum number of files in one Tmarks.
local MARKS <const> = 1000

--- Whether the caller is one of SQLite's calls ([`ninep_client.apart`]).
local apart = false

local class Client is FileTree.Disk
  --- A `tcp://`, `ws://` or `wss://` URL, if it is a string.
  address: Net.Address | string
  --- Returns the bytes of the connection to use in place of an address. Once it has ended there is no other.
  held?: function(): (Wire) | (nil, string, integer)
  --- The process that serves; 0 for one that is not known.
  server: integer
  --- The path there that is the root here; "" for the whole.
  part: string
  --- Whether the server is one of cosmic's that serves a disk.
  on_disk: boolean
  mut session?: Session
  --- The one that is being agreed on.
  mut early?: Session
  --- Whether the mount has closed, so that no call connects again.
  mut ended: boolean
  --- The connection for SQLite's calls ([`ninep_client.apart`]).
  mut aside?: Session
  --- One task makes the connection that others then use too.
  making: Poll.Flight

  --- Connects, and agrees on the version and the root.
  function begun(self): (Session) | (nil, string, integer)
    local held = self.held
    if self.ended or (held ~= nil and self.session ~= nil) then
      return nil, GONE, sys.ECONNREFUSED
    end
    local wire: Wire? = nil
    local why, errno: string?, integer? = nil, nil
    if held ~= nil then
      wire, why, errno = held()
    else
      wire, why, errno = connected(self.address, self.server)
    end
    if wire == nil then return nil, why!, errno! end
    if self.ended then
      wire:close()
      return nil, GONE, sys.ECONNREFUSED
    end
    local session = session_on(wire)
    self.early = session
    local _ <close> = Defer.new(function() self.early = nil end)
    local function attach_as(name: string): (function(tag: integer): string)
      return function(tag: integer): string
        return ninep.encode(ninep.Tattach, tag, { 0, ninep.NOFID, name, self.part, sys.geteuid() })
      end
    end
    local agreed = false
    local last: {Slot} = {}
    for _, version in ipairs({ ninep.WORDED, ninep.VERSION }) do
      if agreed then break end
      local function ask(tag: integer): string
        return ninep.encode(ninep.Tversion, tag, { ninep.MSIZE, version })
      end
      -- One of cosmic's servers takes the attach with the version, which saves a wait. Another refuses both, or says nothing
      -- to the attach, so nobody waits for that. Only cosmic's servers know the name as the number of a process.
      local slots = if version == ninep.WORDED then session:send(ask, attach_as(tostring(session.pid))) else session:send(ask) end
      local reply, ask_why, ask_errno = session:all({ slots[1]! })
      if reply == nil then
        local lost = session.gone
        session:drop()
        -- What this is for is not sent yet.
        if lost then return nil, GONE, sys.ECONNREFUSED end
        return nil, ask_why, ask_errno
      end
      agreed = reply:str(2) == version or reply:str(2) == ninep.VERSION
      session.worded = reply:str(2) == ninep.WORDED
      session.msize = math.min(math.max(reply:int(1), ninep.LEAST), ninep.MSIZE)
      last = { slots[2] or session:send(attach_as(""))[1]! }
    end
    if not agreed then
      session:drop()
      return nil, "the program that serves these files does not speak " .. ninep.VERSION, 0
    end
    local attached, attach_why, attach_errno = session:all(last)
    if attached == nil then
      local lost = session.gone
      session:drop()
      if lost then return nil, GONE, sys.ECONNREFUSED end
      return nil, attach_why, attach_errno
    end
    session.root_is_dir = (attached:int(1) & ninep.QTDIR) ~= 0
    return session
  end

  --- Ends each connection, and each call that waits for one. There is none after this.
  function hang_up(self)
    self.ended = true
    local session, early, aside = self.session, self.early, self.aside
    if session ~= nil then session:drop() end
    if early ~= nil then early:drop() end
    if aside ~= nil then aside:drop() end
  end

  --- The connection that the caller has to use, if it was made.
  function its_session(self): Session?
    return if apart and self.held == nil then self.aside else self.session end
  end

  --- The connection of this process.
  function connection(self): (Session) | (nil, string, integer)
    while true do
      local session = self:its_session()
      if session ~= nil and not session.gone and session.pid == sys.getpid() then return session end
      if apart and self.held == nil then
        local begun, why, errno = self:begun()
        if begun == nil then return nil, why, errno end
        self.aside = begun
        return begun
      elseif parks() and self.making:under_way() then
        if self.making:wait_out() == nil then return nil, refused(sys.EINTR) end
      else
        local _ <close> = self.making:begin()
        local begun, why, errno = self:begun()
        if begun == nil then return nil, why, errno end
        self.session = begun
        return begun
      end
    end
  end

  --- Walks a new fid to `path` and sends what `makes` make with it, together. Returns the replies to those, the session
  --- and the fid, which the caller must close. The fid is closed here if any of that is refused. With `ahead`, which needs
  --- an open among `makes`, one of cosmic's servers is also asked for the beginning of the file. The last reply is then
  --- that Rread, or the refusal of it for a file that is not steady. Where nothing is at `path`, the last value is
  --- as [`FileTree.Tree`] has it for `look`.
  function walked(self, path: string, ahead: boolean, ...: function(tag: integer, fid: integer): string): ({Message}, Session, integer) |
      (nil, string, integer, boolean?)
    local session, no_session, session_errno = self:connection()
    if session == nil then return nil, no_session, session_errno, nil end
    local fid = session:new_fid()
    local walks = walks_of(path)
    -- The fid of a directory on the way to a path of more names than one walk takes; 0 for the root.
    local above = if #walks > 1 then session:new_fid() else 0 end
    local makes: mut {function(tag: integer): string} = {}
    for i, names in ipairs(walks) do
      makes[#makes + 1] = function(tag: integer): string
        return ninep.walk(tag, if i == 1 then 0 else above end, if i == #walks then fid else above end, names)
      end
    end
    for _, make in ipairs({ ... }) do
      makes[#makes + 1] = function(tag: integer): string return make(tag, fid) end
    end
    local needed = #makes
    if ahead and session.worded then
      makes[#makes + 1] = function(tag: integer): string
        return ninep.encode(ninep.Tread, tag, { fid, ninep.BEGINNING, ahead_of(session) })
      end
    end
    local settled = false
    -- A kill ends the task as it waits, and the file may be open by then.
    local _ <close> = Defer.new(function()
      if above ~= 0 then session:clunk(above, true) end
      if not settled then session:clunk(fid, false) end
    end)
    local slots: mut {Slot} = {}
    local last, why, errno: Message?, string?, integer? = nil, nil, nil
    local function sends(from: integer, upto: integer)
      for _, slot in ipairs(session:send(table.unpack(makes, math.max(from, 1), math.min(upto, #makes)))) do
        slots[#slots + 1] = slot
      end
    end
    -- A walk that ends early leaves its fid where it was. So the last one starts only from the right directory, and makes
    -- a fid of its own: what is sent with it is then done at `path` or refused.
    local led = true
    if above ~= 0 then
      sends(1, #walks - 1)
      last, why, errno = session:all(slots)
      for i = 1, #walks - 1 do
        local reply = slots[i]!.reply
        led = led and last ~= nil and reply ~= nil and #reply.qids == #walks[i]!
      end
    end
    if led then
      sends(#walks, #makes)
      last, why, errno = session:all({ table.unpack(slots, 1, math.min(needed, #slots)) })
    else
      last = nil
    end
    if last ~= nil and needed < #slots then
      local extra, extra_why, extra_errno = session:all({ slots[#slots]! })
      -- Without a reply, the wait was cancelled or the connection ended.
      if extra == nil and slots[#slots]!.reply == nil then
        last, why, errno = nil, extra_why, extra_errno
      end
    end
    -- A walk that ends early is answered with the names that are there.
    local whole = true
    -- Whether the last name that is there is a directory, and how many are not there. A file that was the root can be a
    -- directory by now.
    local in_dir: boolean? = if session.root_is_dir then true else nil end
    local lacks = 0
    local through_link = false
    for i, names in ipairs(walks) do
      local slot = slots[i]
      local reply = if slot ~= nil then slot.reply else nil end
      if not whole then
        lacks = lacks + #names
      elseif reply ~= nil and reply.type == ninep.Rwalk then
        local qid = reply.qids[#reply.qids]
        if qid ~= nil then
          in_dir = (qid.type & ninep.QTDIR) ~= 0
          through_link = (qid.type & ninep.QTSYMLINK) ~= 0
        end
        lacks = #names - #reply.qids
        whole = lacks == 0
      end
    end
    if last ~= nil and whole then
      local replies: mut {Message} = {}
      for i = #walks + 1, #slots do
        local reply = slots[i]!.reply
        if reply ~= nil then replies[#replies + 1] = reply end
      end
      settled = true
      return replies, session, fid
    end
    local made = if slots[#walks] ~= nil then slots[#walks]!.reply else nil end
    if errno == sys.EINTR or (made ~= nil and made.type == ninep.Rwalk and #made.qids == #walks[#walks]!) then
      -- An open that was given up can still empty the file.
      session:clunk(fid, false)
    elseif not session.gone then
      session:free_fid(fid)
    end
    settled = true
    -- Who asked follows the link, which the server does not.
    if through_link and (not whole or errno == sys.ENOTDIR) then
      return nil, sys.errno_message(sys.ELOOP), sys.ELOOP, nil
    end
    if not whole then
      local absent, absent_errno = refused(if in_dir == false then sys.ENOTDIR else sys.ENOENT end)
      return nil, absent, absent_errno, if in_dir == nil then nil else in_dir and lacks == 1 end
    end
    return nil, why!, errno!, nil
  end

  --- As [`Client.walked`]. With `again`, for questions that change nothing: if the connection was there before and has
  --- ended, as where the server was started again, it connects and asks once more. An open to read counts as one, also of a
  --- file that a service makes something new for, such as `clone`: where the connection ended and not the service, an
  --- unused one can stay.
  function walked_again(self, path: string, again: boolean, ahead: boolean, ...: function(tag: integer, fid: integer): string): ({Message}, Session, integer) |
      (nil, string, integer, boolean?)
    local had = self:its_session()
    local lived = had ~= nil and not had.gone
    local replies, session, fid, in_dir = self:walked(path, ahead, ...)
    if replies ~= nil then return replies, session, fid end
    if again and lived and had!.gone and fid ~= sys.EINTR then
      return self:walked(path, ahead, ...)
    end
    return nil, session, fid, in_dir
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    local replies, session, fid, in_dir = self:walked_again(path, true, false, function(tag: integer, fid: integer): string
      return ninep.encode(ninep.Tgetattr, tag, { fid, ninep.GETATTR_BASIC })
    end)
    if replies == nil then return nil, session, fid, in_dir end
    local look = look_of(replies[1]!)
    if look.kind == "link" then
      local read, why, errno = session:all(session:send(function(tag: integer): string
        return ninep.encode(ninep.Treadlink, tag, { fid })
      end))
      session:clunk_later(fid, true)
      if read == nil then return nil, why, errno, nil end
      return { ...look, target = read:str(1) }
    end
    session:clunk_later(fid, true)
    return look
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    local offset, asked = 0, 0
    local function entries_at(tag: integer, fid: integer): string
      local session = self:its_session()
      asked = (if session ~= nil then session.msize else ninep.LEAST end) - ninep.HEAD
      return ninep.encode(ninep.Treaddir, tag, { fid, offset, asked })
    end
    local replies, session, fid = self:walked_again(path, true, false, function(tag: integer, fid: integer): string
      return ninep.encode(ninep.Tlopen, tag, { fid, ninep.O_DIRECTORY })
    end, entries_at)
    if replies == nil then return nil, session, fid end
    local reply = replies[2]!
    local names: mut {string: FileTree.Kind} = {}
    while true do
      local data = reply:str(1)
      local entries = ninep.entries(data)
      if entries == nil or #entries == 0 then break end
      for _, entry in ipairs(entries) do
        if is_part(entry.name) then
          names[entry.name] = if entry.type == ninep.DT_DIR then "dir" elseif entry.type == ninep.DT_LNK then "link" else "file" end
        end
        offset = entry.offset
      end
      if session.worded and #data + ROOM <= asked then break end
      local more, why, errno = session:all(session:send(function(tag: integer): string
        return entries_at(tag, fid)
      end))
      if more == nil then
        session:clunk(fid, true)
        return nil, why, errno
      end
      reply = more
    end
    session:clunk_later(fid, true)
    return names
  end

  --- Asks for a change of a name in the directory of `path`, which goes on where the calling task is cancelled.
  function change(self, path: string, make: function(tag: integer, fid: integer, name: string): string): (true) | (false, string, integer)
    local parent, name = FileTree.parent_of(path), FileTree.name_of(path)
    local done, why, errno = false, "", 0
    wholly(function()
      local replies, session, fid = self:walked(parent, false, function(tag: integer, fid: integer): string
        return make(tag, fid, name)
      end)
      if replies == nil then
        why, errno = session, fid
        return
      end
      session:clunk_later(fid, true)
      done = true
    end)
    if done then return true end
    return false, why, errno
  end

  function make_directory(self, path: string, mode: integer): (true) | (false, string, integer)
    return self:change(path, function(tag: integer, fid: integer, name: string): string
      return ninep.encode(ninep.Tmkdir, tag, { fid, name, mode, sys.getegid() })
    end)
  end

  function make(self, path: string): (true) | (false, string, integer)
    return self:make_directory(path, 0x1ed)
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    local session, no_session, session_errno = self:connection()
    if session == nil then return false, no_session, session_errno end
    -- A connection that ended before is found here, where nothing was sent yet.
    if not session.reading then session:drain() end
    if session.gone then return false, GONE, sys.ECONNREFUSED end
    if not session.worded or #data + #FileTree.name_of(path) + ninep.STORE_HEAD > session.msize then
      return false, refused(sys.EOPNOTSUPP)
    end
    return self:change(path, function(tag: integer, fid: integer, name: string): string
      return ninep.encode(ninep.Tstore, tag, { fid, name, mode, if kept then ninep.STORE_KEPT else 0 end, data })
    end)
  end

  function link(self, path: string, target: string): (true) | (false, string, integer)
    return self:change(path, function(tag: integer, fid: integer, name: string): string
      return ninep.encode(ninep.Tsymlink, tag, { fid, name, target, sys.getegid() })
    end)
  end

  function take_away(self, path: string, what: FileTree.Removal): (true) | (false, string, integer)
    local flags = if what == "dir" then ninep.REMOVE_DIR elseif what == "tree" then ninep.REMOVE_TREE else 0 end
    return self:change(path, function(tag: integer, fid: integer, name: string): string
      return ninep.encode(ninep.Tunlinkat, tag, { fid, name, flags })
    end)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    return self:take_away(path, "file")
  end

  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local done, why, errno = false, "", 0
    wholly(function()
      local replies, session, fid = self:walked(path, false, function(tag: integer, fid: integer): string
        return sets(tag, fid, mode, modified)
      end)
      if replies == nil then
        why, errno = session, fid
        return
      end
      session:clunk_later(fid, true)
      done = true
    end)
    if done then return true end
    return false, why, errno
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    return self:move(ninep.Trenameat, from, to)
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    return self:move(ninep.Trenamenew, from, to)
  end

  function marks(self, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    local order: mut {integer} = {}
    for id in pairs(ids) do
      order[#order + 1] = id
    end
    local marks: mut {integer: FileTree.Mark} = {}
    local first, most = 1, MARKS
    while first <= #order do
      local session, no_session, session_errno = self:connection()
      if session == nil then return nil, no_session, session_errno end
      local last = math.min(first + most - 1, #order)
      local parts: mut {string} = {}
      for i = first, last do
        parts[#parts + 1] = string.pack("<i8B", order[i]!, if ids[order[i]!] == true then 1 else 0 end)
      end
      local reply, why, errno = session:all(session:send(function(tag: integer): string
        return ninep.encode(ninep.Tmarks, tag, { 0, table.concat(parts) })
      end))
      if reply == nil then
        if errno ~= Socket.ENAMETOOLONG or last == first then return nil, why, errno end
        -- Their paths are too long for one reply.
        most = (last - first + 1) // 2
        continue
      end
      local came = ninep.marks(reply:str(1), last - first + 1)
      if came == nil then return nil, "the server did not answer with a mark for each file", 0 end
      for i, mark in ipairs(came) do
        marks[order[first + i - 1]!] = mark
      end
      first = last + 1
    end
    return marks
  end

  function listen(self): (FileTree.News) | (nil, string, integer)
    local session, no_session, session_errno = self:begun()
    if session == nil then return nil, no_session, session_errno end
    local heard = false
    local _ <close> = Defer.new(function()
      if not heard then session:drop() end
    end)
    local first, why, errno = session:all(session:send(asks_news))
    if first == nil then return nil, why, errno end
    local news: News = { fd = session.wire.fd, session = session, slot = session:send(asks_news)[1]! }
    heard = true
    return news
  end

  function hear(self, told: function(what: {FileTree.Change}?)): integer
    local session, _, session_errno = self:connection()
    if session == nil then return session_errno end
    -- Another server may say nothing at all to a question that it does not know.
    if not session.worded then return sys.EOPNOTSUPP end
    while true do
      local news, _, errno = session:all(session:send(asks_news))
      if news == nil then return errno end
      told(if news:int(1) == 1 then ninep.changed(news:str(2)) else nil end)
    end
  end

  function fetch(self, path: string, most: integer): (FileTree.Fetched) | (nil, string, integer)
    local replies, session, fid = self:walked_again(path, true, true, function(tag: integer, fid: integer): string
      return ninep.encode(ninep.Tlopen, tag, { fid, 0 })
    end, asks)
    if replies == nil then return nil, session, fid end
    local open = self:opened(session, fid, { reads = true, writes = false, appends = false, empties = false }, replies[1]!, replies[2]!, replies[3])
    local look = look_of(replies[2]!)
    if look.on_disk ~= true or look.kind ~= "file" or look.size > most then
      return { look = look, data = nil, open = open }
    end
    local _ <close> = Defer.new(function() local _, _ = open:close(true) end)
    local beginning = replies[3]
    local came = beginning ~= nil and beginning.type == ninep.Rread
    local first = if came then beginning!:str(1) else "" end
    -- Less than was asked for is all that there was at that moment.
    if came and #first < ahead_of(session) then
      return { look = look, data = first, open = nil }
    end
    local data, why, errno = self:rest(open, first, look.size, ahead_of(session), math.maxinteger, true)
    if data == nil then return nil, why, errno end
    return { look = look, data = data, open = nil }
  end

  --- Returns `first`, the beginning of a file with about `size` bytes, and what comes after it in `open`, to the end or to `most`
  --- bytes. It asks for `least` bytes at least. `all_given` says that the file gives all that it has up to its end.
  function rest(self, open: FileTree.Open, first: string, size: integer, least: integer, most: integer, all_given: boolean): (string) | (nil, string, integer)
    local parts: mut {string} = { first }
    local at = #first
    while at < most do
      -- One byte more than there should be, so that the same answer tells of the end.
      local count = math.min(math.max(size - at + 1, least), most - at)
      local more, why, errno = open:read(at, count)
      if more == nil then return nil, why, errno end
      parts[#parts + 1] = more
      at = at + #more
      -- A read that gives less than that did not always find the end: the connection can be lost, or the task cancelled. The
      -- next read says so.
      if more == "" or (all_given and at == size and #more < count) then break end
    end
    return table.concat(parts)
  end

  --- Gives what is at `from` the path `to`, by a request of the type `kind`.
  function move(self, kind: integer, from: string, to: string): (true) | (false, string, integer)
    local parent, name = FileTree.parent_of(to), FileTree.name_of(to)
    local done, why, errno = false, "", 0
    wholly(function()
      local found, session, fid = self:walked(parent, false)
      if found == nil then
        why, errno = session, fid
        return
      end
      local moved, move_why, move_errno = self:change(from, function(tag: integer, from_fid: integer, old: string): string
        -- After a lost connection the fid would be another file there, or none: no file has this one.
        local its = if self:its_session() == session then fid else ninep.NOFID end
        return ninep.encode(kind, tag, { from_fid, old, its, name })
      end)
      session:clunk_later(fid, true)
      if moved then
        done = true
      else
        why, errno = move_why, move_errno
      end
    end)
    if done then return true end
    return false, why, errno
  end

  --- Returns all bytes of the file at `path`, or the first `most`. It asks for the open, the size and the beginning together, so
  --- a small file takes one wait, and a longer file two. Returns nil and why if the file cannot be read to its end.
  function whole(self, path: string, most: integer): (string) | (nil, string, integer)
    local asked = 0
    local replies, session, fid = self:walked_again(path, true, false, function(tag: integer, fid: integer): string
      return ninep.encode(ninep.Tlopen, tag, { fid, 0 })
    end, asks, function(tag: integer, fid: integer): string
      local its = self:its_session()
      asked = math.min(math.max(most, 0), if its ~= nil then ahead_of(its) else ninep.LEAST - ninep.HEAD end)
      return ninep.encode(ninep.Tread, tag, { fid, 0, asked })
    end)
    if replies == nil then return nil, session, fid end
    local data = replies[3]!:str(1)
    -- A disk gives all that it has up to the end. A file that a service gives among those of the disk can have more.
    local all_given = is_on_disk(replies[2]!) or is_steady(replies[2]!)
    if data == "" or (all_given and #data < asked) or #data >= most then
      session:clunk(fid, true)
      return data
    end
    local open = self:opened(session, fid, { reads = true, writes = false, appends = false, empties = false }, replies[1]!, replies[2]!)
    local _ <close> = Defer.new(function() local _, _ = open:close(true) end)
    return self:rest(open, data, look_of(replies[2]!).size, asked, most, all_given)
  end

  --- Returns what the server opened, by its reply to the open and to a Tgetattr after that.
  function opened(self, session: Session, fid: integer, how: FileTree.How, opened: Message, attr: Message, beginning?: Message): FileTree.Open
    local steady = opened:int(2) ~= 0
    local on_disk = is_on_disk(attr)
    local open: Remote = {
      steady = steady, on_disk = self.on_disk and on_disk,
      is_dir = (opened:int(1) & ninep.QTDIR) ~= 0, session = session, fid = fid, number = attr:int(4), locks = nil, asked = nil, known = look_of(attr),
      ahead = if not on_disk and beginning ~= nil and beginning.type == ninep.Rread then beginning:str(1) else nil end,
      wrote = how.empties, ahead_at = 0, upto = 0,
      lost = nil, left = false, hurries = false, changes = 0,
      gathers = session.worded and steady and not how.appends and is_steady(attr), kept = {}, kept_at = 0, kept_size = 0,
    }
    if on_disk then open.locks = open end
    return open
  end

  function create(self, path: string, how: FileTree.How, mode: integer, new: boolean): (FileTree.Open) | (nil, string, integer)
    local parent, name = FileTree.parent_of(path), FileTree.name_of(path)
    local open: FileTree.Open? = nil
    local why, errno = "", 0
    wholly(function()
      local replies, session, fid = self:walked(parent, false, function(tag: integer, fid: integer): string
        return ninep.encode(ninep.Tlcreate, tag, { fid, name, flags_of(how) | (if new then ninep.O_EXCL else 0 end), mode, sys.getegid() })
      end, asks)
      if replies == nil then
        why, errno = session, fid
      else
        open = self:opened(session, fid, how, replies[1]!, replies[2]!)
      end
    end)
    local made = open
    if made ~= nil then return made end
    return nil, why, errno
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    local flags = flags_of(how)
    local function opens(tag: integer, fid: integer): string
      return ninep.encode(ninep.Tlopen, tag, { fid, flags })
    end
    local only_reads = how.reads and not how.writes and not self.on_disk
    -- The server may have done an open to write before the connection ended, so that one is not sent again.
    local replies, session, fid = self:walked_again(path, not how.writes, only_reads, opens, asks)
    if replies == nil then return nil, session, fid end
    return self:opened(session, fid, how, replies[1]!, replies[2]!, replies[3])
  end
end

local function client(address: Net.Address | string, server: integer, part: string, on_disk: boolean, held?: function(): (Wire) | (nil, string, integer)): Client
  return {
    address = address, held = held, server = server, part = part, on_disk = on_disk, session = nil, early = nil, ended = false, aside = nil,
    making = Poll.flight("a file that another program serves cannot be used here while a task connects to it"), disk = nil, path_of = nil, counted = nil,
  }
end

local record ninep_client
  type Session = Session
  type Slot = Slot

  --- The tree at the other end of a connection.
  record Over
    tree: FileTree.Tree
    --- Closes the connection, and ends each call that waits for it.
    hang_up: function()
  end

  parks: function(): boolean
  wholly: function(does: function())
  is_cancelled: function(): boolean
  apart: function(): Defer
end

ninep_client.parks = parks
ninep_client.wholly = wholly
ninep_client.is_cancelled = is_cancelled

--- Has the close of `open` wait for nothing: the calling task was cancelled while it wrote.
function ninep_client.hurry(open: FileTree.Open)
  if open is Remote then open.hurries = true end
end

--- Has all that this process asks until the closer that it returns is closed go by another connection. It is for what SQLite
--- calls, which can wait for no task: on the connection of the tasks, one of them can be part way through a message.
function ninep_client.apart(): Defer
  local before = apart
  apart = true
  return Defer.new(function() apart = before end)
end

--- Returns the tree that the process `server` serves at `address`, 0 for one that is not known. `part` is the path there
--- that is the root here, "" for the whole. Nothing is asked before the first call.
function ninep_client.new(address: Net.Address | string, server: integer, part?: string): FileTree.Tree
  return client(address, server, part or "", false)
end

--- As [`ninep_client.new`], for a disk, which one of cosmic's programs serves.
function ninep_client.disk(address: Net.Address | string, server: integer, part?: string): FileTree.Disk
  return client(address, server, part or "", true)
end

--- Returns a connection by `conn`, in a task of [`Poll.run`], for a caller that sends its messages itself, the Tversion first. It can
--- so send together what the calls of a tree send one after another.
function ninep_client.over(conn: Net.Conn): (Session) | (nil, string, integer)
  local wire, why, errno = piped(conn)
  if wire == nil then return nil, why, errno end
  return session_on(wire)
end

--- Connects `tree`, one of [`ninep_client.new`] or [`ninep_client.tree_over`], and asks for its root. Returns nil and a Failure
--- about `path` if that is refused, or takes longer than `timeout_ns`. Not in a coroutine that a task made.
function ninep_client.reach(tree: FileTree.Tree, timeout_ns: integer, path: string): (true) | (nil, Failure)
  if not (tree is Client) then return true end
  local trouble: Failure? = nil
  local late = false
  Poll.within(function()
    local task = Poll.spawn(function()
      local made, why, errno = tree:connection()
      if made == nil then trouble = Failure.of_errno(errno, why, path) end
    end)
    local over = false
    -- A cancel does not end a write that the other end does not take, but the end of the connection does.
    local function give_up()
      if over then return end
      over = true
      tree:hang_up()
      task:cancel()
    end
    -- Also if the calling task is killed.
    local _ <close> = Defer.new(give_up)
    local joined, unjoined = task:join(timeout_ns)
    if joined ~= nil then
      over = true
      return
    end
    give_up()
    Poll.shielded(function() local _, _ = task:join() end)
    late = unjoined.kind == "timeout"
    trouble = unjoined
  end)
  if late then
    return nil, Failure.timeout("the program that serves these files did not answer in time", path)
  end
  local why = trouble
  if why == nil then return true end
  return nil, why
end

--- Whether `tree` is one file and no directory, as the last connection to it said. This asks nothing, so it is false before the first.
function ninep_client.is_file(tree: FileTree.Tree): boolean
  local session = if tree is Client then tree:its_session() else nil end
  return session ~= nil and not session.root_is_dir
end

--- Ends the connections of `tree`, one of [`ninep_client.new`]. Each later call for a file fails.
function ninep_client.hang_up(tree: FileTree.Tree)
  if tree is Client then tree:hang_up() end
end

--- Returns what is served at the other end of the connection `stream`, whose bytes `held` gives.
local function over(stream: Stream.Duplex, part: string, held: function(): (Wire) | (nil, string, integer)): ninep_client.Over
  local made = client("", 0, part, false, held)
  return { tree = made, hang_up = function()
    made:hang_up()
    -- It may not have been used.
    local _, _ = stream:abort()
  end }
end

--- Returns what is served at the other end of `conn`, in a task of [`Poll.run`]: the `part` of it, "" for the whole.
function ninep_client.tree_over(conn: Net.Conn, part?: string): ninep_client.Over
  return over(conn, part or "", function(): (Wire) | (nil, string, integer)
    -- How long the program waits for one answer says nothing of files that are quiet.
    conn:set_timeout(nil)
    if not conn:turns() then return piped(conn) end
    return plain(conn)!
  end)
end

--- Returns what is served at the other end of `socket`, as [`ninep_client.tree_over`] does.
function ninep_client.tree_over_websocket(socket: WebSocket.Socket, part: string): ninep_client.Over
  return over(socket.conn, part, function(): (Wire) | (nil, string, integer)
    local sockets = require("internal.cosmic.ninep_websocket")
    local wire = sockets.client(socket)
    if wire ~= nil then return wire end
    return piped(sockets.bytes(socket))
  end)
end

return ninep_client
