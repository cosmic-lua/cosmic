--- Internal: serves any files that [`./internal/cosmic/mounted_files.tl`] describes, a volume's or those that functions
--- say, as a disk at a socket (doc/guides/disk.md). [`./internal/cosmic/remote_files.tl`] is the other end.
---
--- Each connection is one session, and the server answers its requests in their order. What a session opened and the
--- locks it took are its own: they go when its connection ends, also where its program was killed. A connection that
--- begins with "attach" is a stream instead, which a session opened.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local MountedFiles = require("internal.cosmic.mounted_files")
local type Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local disk_wire = require("internal.cosmic.disk_wire")
local Raw = require("internal.cosmic.sqlite")
local sys = require("cosmic.sys")

local type Files = MountedFiles.Files
local type Holder = MountedFiles.Holder

local record Options
  --- The variables whose values each session tells, for the files to be other ones for each.
  variables?: {string}
  --- Whether a file is read and written whole, so that no database can be one: told to each session.
  whole?: boolean
  --- The files for a session that told these values.
  for_asker?: function(asker: {string: string}): Files
  --- Writes the stream at `path` to `reader`, for one who told `asker`, until it ends. Without it, no stream is served.
  stream?: function(path: string, asker: {string: string}, reader: Stream.Writer): (true) | (nil, string, integer)
end

--- A number for each lock of SQLite that a session takes, apart from the descriptors of this process.
local last_key = 0

--- Returns the file beside the database `id` of `files` that holds SQLite's locks for every program, as
--- [`./internal/cosmic/volume_calls.tl`] names it; nil for files that nobody but this process has.
local function beside(files: Files, id: integer): string?
  local locks = files.locks
  if locks == nil then return nil end
  return locks .. tostring(id) .. "-db"
end

--- Returns whether the lock `key` gets SQLite's lock `level` on the database `id`, or goes down to it. A volume in a
--- file has it on the file beside, as a program that opens the volume itself does.
local function database_lock(files: Files, id: integer, key: integer, level: integer): boolean
  local path = beside(files, id)
  if path ~= nil then return Raw.beside_lock(path, key, level) end
  return files:lock_database(id, key, level)
end

local function no(tag: string, why: string, errno: integer): {string}
  return { tag, "no", why, disk_wire.errno_name(errno) }
end

local function ok(tag: string, ...: string): mut {string}
  return { tag, "ok", ... }
end

--- The errnos that cosmic.sys does not name, with the same numbers on Linux and macOS.
local EIO <const>, ENXIO <const> = 5, 6

--- What one connection opened and holds.
local class Session
  mut files: Files
  options: Options
  --- How many descriptors of each file the session counts.
  mut counts: mut {integer: integer}
  --- The holders of flocks, by the number that the session gave each, and the file each holds.
  mut holders: mut {string: {holder: Holder, id: integer}}
  --- The keys of SQLite's locks, by the file and the descriptor that the session gave.
  mut databases: mut {string: {id: integer, key: integer}}

  function holder(self, id: integer, number: string): Holder
    local held = self.holders[number]
    if held == nil or held.id ~= id then
      held = { holder = { lock = -1 }, id = id }
      self.holders[number] = held
    end
    return held.holder
  end

  function key(self, id: integer, fd: string): integer
    local at = tostring(id) .. ":" .. fd
    local held = self.databases[at]
    if held == nil then
      last_key = last_key - 1
      held = { id = id, key = last_key }
      self.databases[at] = held
    end
    return held.key
  end

  --- Lets go of all that the session holds.
  function release(self)
    local files = self.files
    for _, held in pairs(self.databases) do
      local _ = database_lock(files, held.id, held.key, 0)
    end
    self.databases = {}
    for _, held in pairs(self.holders) do
      local _ = files:lock(held.id, held.holder, "unlock")
    end
    self.holders = {}
    for id, count in pairs(self.counts) do
      for _ = 1, count do
        local _, _, _ = files:count(id, -1)
      end
    end
    self.counts = {}
  end

  --- The reply to `request`.
  function answer(self, request: {string}): {string}
    local tag, verb = request[1] or "", request[2] or ""
    local files = self.files
    local function node_reply(node?: MountedFiles.Node, why?: string, errno?: integer): {string}
      if node == nil then return no(tag, why or "", errno or 0) end
      local reply: mut {string} = ok(tag)
      disk_wire.put_node(reply, node)
      return reply
    end
    local function done(yes: boolean, why?: string, errno?: integer): {string}
      return if yes then ok(tag) else no(tag, why or "", errno or 0) end
    end
    local a, b, c = request[3] or "", request[4] or "", request[5] or ""
    if verb == "hello" then
      if a ~= disk_wire.VERSION then
        return no(tag, "this disk speaks " .. disk_wire.VERSION, disk_wire.errno_of("EPROTO"))
      end
      return ok(tag, disk_wire.VERSION, if self.options.whole == true then "whole" else "" end, table.unpack(self.options.variables or {}))
    elseif verb == "env" then
      local for_asker = self.options.for_asker
      if for_asker ~= nil then
        local asker: mut {string: string} = {}
        for i = 3, #request - 1, 2 do
          asker[request[i]!] = request[i + 1]!
        end
        self:release()
        self.files = for_asker(asker)
      end
      return ok(tag)
    elseif verb == "find" then
      local node, why, errno = files:find(a)
      return node_reply(node, why, errno)
    elseif verb == "held" then
      local node, why, errno = files:held(disk_wire.integer(a))
      return node_reply(node, why, errno)
    elseif verb == "list" then
      local names, why, errno = files:list(a)
      if names == nil then return no(tag, why, errno) end
      local reply: mut {string} = ok(tag)
      for name, kind in pairs(names) do
        reply[#reply + 1] = name
        reply[#reply + 1] = kind
      end
      return reply
    elseif verb == "make" then
      local node, why, errno = files:make(a, disk_wire.kind(b), disk_wire.integer(c), request[6])
      return node_reply(node, why, errno)
    elseif verb == "temp" then
      local node, why, errno = files:make_temporary(a, disk_wire.integer(b))
      return node_reply(node, why, errno)
    elseif verb == "open" then
      local node, why, errno = files:find(a)
      if node == nil then return no(tag, why, errno) end
      local id, open_why, open_errno = files:open(node, disk_wire.how(b))
      if id == nil then return no(tag, open_why, open_errno) end
      return ok(tag, tostring(id))
    elseif verb == "count" then
      local id, by = disk_wire.integer(a), disk_wire.integer(b)
      local now = (self.counts[id] or 0) + by
      if now < 0 then return no(tag, sys.errno_message(sys.EBADF), sys.EBADF) end
      if now > 0 then self.counts[id] = now else self.counts[id] = nil end
      local yes, why, errno = files:count(id, by)
      return done(yes, why, errno)
    elseif verb == "settle" then
      local yes, why, errno = files:settle(disk_wire.integer(a))
      return done(yes, why, errno)
    elseif verb == "unlink" then
      local yes, why, errno = files:unlink(a)
      return done(yes, why, errno)
    elseif verb == "rmdir" then
      local yes, why, errno = files:rmdir(a)
      return done(yes, why, errno)
    elseif verb == "rmtree" then
      local yes, why, errno = files:remove_tree(a)
      return done(yes, why, errno)
    elseif verb == "rename" then
      local also: MountedFiles.Move? = nil
      if request[6] ~= nil and request[7] ~= nil then
        also = { from = request[6]!, to = request[7]! }
      end
      local yes, why, errno = files:rename(a, b, c == "new", also)
      return done(yes, why, errno)
    elseif verb == "set" then
      local yes, why, errno = files:set(disk_wire.integer(a), disk_wire.maybe(b), disk_wire.maybe(c))
      return done(yes, why, errno)
    elseif verb == "read" then
      local got, why, errno = files:read(disk_wire.integer(a), disk_wire.integer(b), math.min(disk_wire.integer(c), disk_wire.PIECE))
      if got == nil then return no(tag, why, errno) end
      return ok(tag, got)
    elseif verb == "write" then
      local ends, why, errno = files:write(disk_wire.integer(a), disk_wire.maybe(b), c)
      if ends == nil then return no(tag, why, errno) end
      return ok(tag, tostring(ends))
    elseif verb == "resize" then
      local yes, why, errno = files:resize(disk_wire.integer(a), disk_wire.integer(b))
      return done(yes, why, errno)
    elseif verb == "lock" then
      local id = disk_wire.integer(a)
      local holder = self:holder(id, b)
      local got = files:lock(id, holder, c)
      if c == "unlock" then self.holders[b] = nil end
      return ok(tag, if got then "1" else "0" end)
    elseif verb == "dblock" then
      local id, level = disk_wire.integer(a), disk_wire.integer(c)
      local got = database_lock(files, id, self:key(id, b), level)
      if level == 0 then self.databases[tostring(id) .. ":" .. b] = nil end
      return ok(tag, if got then "1" else "0" end)
    elseif verb == "reserved" then
      local id = disk_wire.integer(a)
      local path = beside(files, id)
      -- A lock of its own, which holds nothing, asks.
      if path ~= nil then
        return ok(tag, if Raw.beside_lock(path, self:key(id, "reserved"), -1) then "1" else "0" end)
      end
      for _, level in pairs(files.database_locks[id] or {}) do
        if level > 1 then return ok(tag, "1") end
      end
      return ok(tag, "0")
    elseif verb == "marks" then
      local ids: mut {integer: boolean} = {}
      for i = 3, #request - 1, 2 do
        ids[disk_wire.integer(request[i])] = request[i + 1] == "1"
      end
      local marks, why, errno = files:marks(ids)
      if marks == nil then return no(tag, why, errno) end
      local reply: mut {string} = ok(tag)
      for id, mark in pairs(marks) do
        reply[#reply + 1] = tostring(id)
        reply[#reply + 1] = mark.name
        reply[#reply + 1] = mark.state
      end
      return reply
    end
    return no(tag, "this disk has no verb " .. verb, sys.ENOSYS)
  end
end

--- A disk that is served. Close it to stop.
local class Served
  listener: Net.Listener
  tasks: mut {Poll.Task: boolean}
  --- The sessions that have not ended.
  sessions: mut {Session: boolean}
  --- How many changes the files had, and where those who watch wait for the next.
  mut changed: integer
  news: Poll.Notifier
  mut closed: boolean

  --- Stops taking connections, and ends each session, which lets go of what it holds at once: the files may close next.
  function close(self)
    if self.closed then return end
    self.closed = true
    local _, _ = self.listener:close()
    for session in pairs(self.sessions) do
      session:release()
    end
    for task in pairs(self.tasks) do
      task:cancel()
    end
  end

  function __close(self)
    self:close()
  end

  function spawn(self, does: function())
    local task: Poll.Task? = nil
    task = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local ended = task
        if ended ~= nil then self.tasks[ended] = nil end
      end)
      does()
    end)
    if not task:has_ended() then self.tasks[task] = true end
  end
end

--- Writes the stream at `path` to `conn`, and stops when the reader goes.
local function streams(files: Files, options: Options, conn: Net.Conn, request: {string})
  local stream = options.stream
  local tag = request[1] or ""
  if stream == nil then
    local _, _ = disk_wire.send(conn, no(tag, sys.errno_message(ENXIO), ENXIO))
    return
  end
  local asker: mut {string: string} = {}
  for i = 5, #request - 1, 2 do
    asker[request[i]!] = request[i + 1]!
  end
  local for_asker = options.for_asker
  if for_asker ~= nil then files = for_asker(asker) end
  local path = request[3] or "/"
  local node, why, errno = files:find(path)
  if node == nil then
    local _, _ = disk_wire.send(conn, no(tag, why, errno))
    return
  end
  if node.kind ~= "fifo" then
    local _, _ = disk_wire.send(conn, no(tag, sys.errno_message(sys.EACCES), sys.EACCES))
    return
  end
  if disk_wire.send(conn, ok(tag)) == nil then return end
  local telling = Poll.spawn(function()
    -- A reader that goes ends the writes, whatever the function makes of that.
    local _, _ = pcall(stream, path, asker, conn)
    local _, _ = conn:close()
  end)
  -- A reader sends nothing: this ends as it goes, or with the stream.
  while true do
    local more = conn:read()
    if more == nil or more == false then break end
  end
  telling:cancel()
end

--- Writes a byte to `conn` after each change of the files, until the watcher goes.
local function tells(served: Served, conn: Net.Conn, request: {string})
  if disk_wire.send(conn, ok(request[1] or "")) == nil then return end
  local seen = served.changed
  local telling = Poll.spawn(function()
    while true do
      while seen == served.changed do
        if served.news:wait() == nil then return end
      end
      seen = served.changed
      if conn:write("c") == nil then return end
    end
  end)
  -- A watcher sends nothing: this ends as it goes.
  while true do
    local more = conn:read()
    if more == nil or more == false then break end
  end
  telling:cancel()
end

--- Answers one connection until it ends.
local function converse(served: Served, files: Files, options: Options, conn: Net.Conn)
  local session: Session = { files = files, options = options, counts = {}, holders = {}, databases = {} }
  served.sessions[session] = true
  local _ <close> = Defer.new(function()
    served.sessions[session] = nil
    session:release()
  end)
  while true do
    local request = disk_wire.receive(conn)
    if request == nil then return end
    if request[2] == "attach" then
      streams(session.files, options, conn, request)
      return
    end
    if request[2] == "watch" then
      tells(served, conn, request)
      return
    end
    local reply: {string} = {}
    local ran, raised = pcall(function() reply = session:answer(request) end)
    if not ran then reply = no(request[1] or "", tostring(raised), EIO) end
    if disk_wire.send(conn, reply) == nil then return end
  end
end

local record disk_server
  type Options = Options
  type Served = Served
end

--- Serves `files` to each connection of `listener`, in tasks of [`Poll.run`], until it is closed.
function disk_server.serve(files: Files, listener: Net.Listener, options?: Options): Served
  local given = options or {}
  local served: Served = { listener = listener, tasks = {}, sessions = {}, changed = 0, news = Poll.notifier(), closed = false }
  -- Who watches here is told too.
  local before = files.told
  files.told = function()
    if before ~= nil then before() end
    served.changed = served.changed + 1
    served.news:notify_all()
  end
  served:spawn(function()
    while true do
      local conn, trouble = listener:accept()
      if conn ~= nil then
        served:spawn(function()
          local _ <close> = Defer.new(function() local _, _ = conn:close() end)
          converse(served, files, given, conn)
        end)
      elseif trouble.kind == "closed" or trouble.kind == "cancelled" or Clock.sleep(Clock.ms(20)) == nil then
        -- Any other trouble, such as no descriptor left, may pass.
        return
      end
    end
  end)
  return served
end

return disk_server
