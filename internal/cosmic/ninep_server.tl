--- Internal: serves a tree of files ([`./internal/cosmic/file_tree.tl`]) to each connection of a listener, in 9P2000.L
--- ([`./internal/cosmic/ninep.tl`]). [`./internal/cosmic/ninep_client.tl`] is one other end, and any client of 9P2000.L is
--- another.
---
--- The requests on one fid are answered in their order, so a client can send a walk, an open and a read together. Those on
--- other fids are answered meanwhile. A read of a file that can hold more later has a task of its own: it can wait for as
--- long as the file has nothing, and a write to the same fid or a Tclunk does not wait for it. A Tflush cancels what only
--- looks or reads. Any other request goes on to its end, as a change is never left half made.
---
--- The attach name is the path of the directory that the client has as its root, "" for all. Each attach has its own tree, by
--- the name of its user. What a session opened goes
--- with its connection. There is no Tauth, and no file is made: a program makes, removes and renames only what the tree lets it.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local FileTree = require("internal.cosmic.file_tree")
local type Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local type Message = ninep.Message
local type Tree = FileTree.Tree

--- Linux's errnos that a reply needs.
local EIO <const>, EBADF <const>, ENOTDIR <const>, EINVAL <const>, EPROTO <const>, EOPNOTSUPP <const> = 5, 9, 20, 22, 71, 95

--- A request with no reply yet.
local record Request
  message: Message
  lane: Lane
  --- The task of a read that may wait; nil for any other request, which the lane's task answers.
  mut reading?: Poll.Task
  --- The tags of the Tflush that name it, whose replies come after its own.
  flushes: mut {integer}
end

--- A task that answers lanes, one after another.
local record Worker
  mut task?: Poll.Task
end

--- A fid, with the requests on it.
local record Lane
  number: integer
  --- The requests that wait for the one before them.
  mut queue: mut {Request}
  --- Whether a task answers them, or is about to.
  mut working: boolean
  --- That task, once it began, and the request that it answers.
  mut worker?: Worker
  mut request?: Request
  --- The path of the file; nil before the walk or attach that makes the fid, and after its clunk.
  mut path?: string
  --- The path that its attach named. A walk to `..` goes no higher.
  mut root: string
  --- The files for the user that its attach named; nil before that.
  mut tree?: Tree
  mut open?: FileTree.Open
  --- Whether the client said that what it wrote is a part, by a write at an offset below 0.
  mut lacks: boolean
  --- Whether it was opened to be read, and to be written.
  mut reads_it: boolean
  mut writes_it: boolean
  --- The version in the qid of the open file: 0 for one that is not steady ([`FileTree.Look`]).
  mut version: integer
  --- The entries of an open directory, made at its first Treaddir.
  mut entries?: {ninep.Entry}
end

--- The version of the last steady file that was opened: each can hold other bytes than the one before.
local last_version = 0

--- Returns the qid of the file at `path`.
local function qid_of(path: string, look: FileTree.Look, version?: integer): ninep.Qid
  return {
    type = if look.kind == "dir" then ninep.QTDIR else 0 end,
    version = version or 0,
    path = FileTree.number_of(path),
  }
end

--- Returns `path` with the step `name`; nil for one that is no name.
local function stepped(path: string, name: string): string?
  if name == ".." then
    local up = path:match("^(.*)/[^/]*$")
    return if up == nil or up == "" then "/" else up end
  end
  if not FileTree.is_name(name) then return nil end
  return (if path == "/" then "" else path end) .. "/" .. name
end

--- Returns the files for the user of an attach.
local type TreeOf = function(user: string): Tree

--- What one connection has open.
local class Session
  tree_of: TreeOf
  --- What it gave, by user.
  trees: mut {string: Tree}
  mut msize: integer
  --- Whether a version was agreed on, and whether a failure goes with its words.
  mut agreed: boolean
  mut worded: boolean
  mut lanes: mut {integer: Lane}
  --- The requests with no reply yet, by tag.
  mut pending: mut {integer: Request}
  --- The replies that the writer is to send, and where it waits for them.
  mut out: mut {string}
  news: Poll.Notifier
  --- The lanes with requests that no task answers yet, and the tasks that wait for one. A task is kept for the next lane:
  --- to make one costs more than a small request.
  ready: mut {Lane}
  idle: Poll.Notifier
  mut ended: boolean

  function say(self, frame: string)
    self.out[#self.out + 1] = frame
    self.news:notify_one()
  end

  function reply(self, kind: integer, tag: integer, values: {ninep.Value})
    self:say(ninep.encode(kind, tag, values))
  end

  --- Refuses the request `tag` with Linux's errno `ecode`.
  function refuse(self, tag: integer, ecode: integer, why?: string)
    if self.worded then
      self:reply(ninep.Rerror, tag, { (why or sys.errno_message(ninep.from_linux(ecode))):sub(1, 1024), ecode })
    else
      self:reply(ninep.Rlerror, tag, { if ecode == 0 then EIO else ecode end })
    end
  end

  --- Refuses it for `why` and this system's `errno`.
  function failed(self, tag: integer, why: string, errno: integer)
    self:refuse(tag, ninep.to_linux(errno) or 0, why)
  end

  --- Counts the reply of `request` as sent.
  function finish(self, request: Request)
    if self.pending[request.message.tag] == request then self.pending[request.message.tag] = nil end
    for _, tag in ipairs(request.flushes) do
      self:reply(ninep.Rflush, tag, {})
    end
  end

  --- Lets go of the file of `lane`, which ends its reads.
  function shut(self, lane: Lane, keeps: boolean): (true) | (false, string, integer)
    local open, whole = lane.open, keeps and not lane.lacks
    lane.open, lane.path, lane.entries, lane.lacks = nil, nil, nil, false
    lane.reads_it, lane.writes_it = false, false
    if open == nil then return true end
    return open:close(whole)
  end

  --- Lets go of all that is open, as the connection ends or begins again, and cancels each request. Returns the tasks that
  --- still end.
  function release(self): {Poll.Task}
    local lanes, pending = self.lanes, self.pending
    self.lanes, self.pending = {}, {}
    local tasks: mut {Poll.Task} = {}
    for _, request in pairs(pending) do
      local task = request.reading
      if task ~= nil then tasks[#tasks + 1] = task end
    end
    --- The files that the program closed before the connection ended, though no task has come to it yet.
    local closed: mut {integer: boolean} = {}
    for number, lane in pairs(lanes) do
      local first, now = lane.queue[1], lane.request
      if first ~= nil and first.message.type == ninep.Tclunk and (now == nil or now.message.type ~= ninep.Twrite) then
        closed[number] = true
      end
      lane.queue = {}
      local worker = lane.worker
      local task = if worker ~= nil then worker.task else nil end
      if task ~= nil then tasks[#tasks + 1] = task end
    end
    for _, task in ipairs(tasks) do
      task:cancel()
    end
    for number, lane in pairs(lanes) do
      local _, _ = self:shut(lane, closed[number] == true)
    end
    return tasks
  end

  function walk(self, lane: Lane, message: Message)
    local from = self.lanes[message:int(1)]
    local path = if from ~= nil then from.path else nil end
    local tree = if from ~= nil then from.tree else nil end
    if from == nil or path == nil or tree == nil or (from ~= lane and lane.path ~= nil) or (from == lane and lane.open ~= nil) then
      self:refuse(message.tag, EBADF)
      return
    end
    local qids: mut {ninep.Qid} = {}
    for _, name in ipairs(message.names) do
      local step = if name == ".." and path == from.root then path else stepped(path, name) end
      local look, why, errno: FileTree.Look?, string?, integer? = nil, "", sys.EINVAL
      if step ~= nil then look, why, errno = tree:look(step) end
      if look == nil then
        -- A client that hears words hears why; to another, the names that are there say how far it came.
        if #qids == 0 or self.worded then
          self:failed(message.tag, why!, errno!)
        else
          self:say(ninep.walked(message.tag, qids))
        end
        return
      end
      local qid = qid_of(step!, look)
      qids[#qids + 1], path = qid, step!
    end
    lane.path, lane.root, lane.tree = path, from.root, tree
    self:say(ninep.walked(message.tag, qids))
  end

  function attach(self, lane: Lane, message: Message)
    -- Nothing here signs in, so there is no fid of a sign-in.
    if lane.path ~= nil or message:int(2) ~= ninep.NOFID then
      self:refuse(message.tag, EBADF)
      return
    end
    local path = "/"
    for name in message:str(4):gmatch("[^/]+") do
      local step = stepped(path, name)
      if step == nil then
        self:refuse(message.tag, EINVAL)
        return
      end
      path = step
    end
    local user = message:str(3)
    local tree = self.trees[user] or self.tree_of(user)
    self.trees[user] = tree
    local look, why, errno = tree:look(path)
    if look == nil then
      self:failed(message.tag, why, errno)
      return
    end
    lane.path, lane.root, lane.tree = path, path, tree
    local qid = qid_of(path, look)
    self:reply(ninep.Rattach, message.tag, { qid.type, qid.version, qid.path })
  end

  function open(self, lane: Lane, tree: Tree, path: string, message: Message)
    if lane.open ~= nil then
      self:refuse(message.tag, EBADF)
      return
    end
    local flags = message:int(2)
    local access = flags & 3
    local how: FileTree.How = {
      reads = access ~= ninep.O_WRONLY,
      writes = access ~= 0,
      appends = (flags & ninep.O_APPEND) ~= 0,
      empties = (flags & ninep.O_TRUNC) ~= 0,
    }
    if (flags & ninep.O_DIRECTORY) ~= 0 then
      -- A program that asks for names opens no file.
      local there, there_why, there_errno = tree:look(path)
      if there == nil then
        self:failed(message.tag, there_why, there_errno)
        return
      elseif there.kind ~= "dir" then
        self:refuse(message.tag, ENOTDIR)
        return
      end
    end
    local open, why, errno = tree:open(path, how)
    if open == nil then
      self:failed(message.tag, why, errno)
      return
    end
    local look, look_why, look_errno = open:look()
    if look == nil or self.lanes[lane.number] ~= lane then
      local _, _ = open:close(false)
      if look == nil then self:failed(message.tag, look_why, look_errno) end
      return
    end
    if look.steady then last_version = last_version % 0xffffffff + 1 end
    lane.reads_it, lane.writes_it = how.reads, how.writes
    lane.open, lane.version = open, if look.steady then last_version else 0 end
    local qid = qid_of(path, look, lane.version)
    self:reply(ninep.Rlopen, message.tag, { qid.type, qid.version, qid.path, self.msize - ninep.HEAD })
  end

  function getattr(self, lane: Lane, tree: Tree, path: string, message: Message)
    local open = lane.open
    local look, why, errno: FileTree.Look?, string?, integer? = nil, nil, nil
    if open ~= nil then
      look, why, errno = open:look()
    else
      look, why, errno = tree:look(path)
    end
    if look == nil then
      self:failed(message.tag, why!, errno!)
      return
    end
    local qid = qid_of(path, look, if open ~= nil then lane.version else 0 end)
    local now = look.modified or (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
    local seconds, ns = now // 1000000000, now % 1000000000
    self:reply(ninep.Rgetattr, message.tag, {
      ninep.GETATTR_BASIC, qid.type, qid.version, qid.path,
      (if look.kind == "dir" then ninep.S_IFDIR else ninep.S_IFREG end) | look.mode, sys.geteuid(), sys.getegid(),
      if look.kind == "dir" then 2 else 1 end, 0, look.size, 4096, (look.size + 511) // 512,
      seconds, ns, seconds, ns, seconds, ns, 0, 0, if look.steady then ninep.STEADY else 0 end, 0,
    })
  end

  function readdir(self, lane: Lane, tree: Tree, path: string, message: Message)
    local entries = lane.entries
    if entries == nil or message:int(2) == 0 then
      local names, why, errno = tree:list(path)
      if names == nil then
        self:failed(message.tag, why, errno)
        return
      end
      local sorted: mut {string} = {}
      for name in pairs(names) do
        sorted[#sorted + 1] = name
      end
      table.sort(sorted)
      local made: mut {ninep.Entry} = {}
      for i, name in ipairs(sorted) do
        local is_dir = names[name] == "dir"
        made[i] = {
          qid = { type = if is_dir then ninep.QTDIR else 0 end, version = 0, path = FileTree.number_of(stepped(path, name) or name) },
          offset = i, type = if is_dir then ninep.DT_DIR else ninep.DT_REG end, name = name,
        }
      end
      lane.entries = made
      entries = made
    end
    local room = math.min(message:int(3), self.msize - ninep.HEAD)
    local parts: mut {string} = {}
    local used = 0
    for i = math.max(message:int(2), 0) + 1, #entries do
      local packed = ninep.entry(entries[i]!)
      if used + #packed > room then break end
      parts[#parts + 1] = packed
      used = used + #packed
    end
    self:reply(ninep.Rreaddir, message.tag, { table.concat(parts) })
  end

  --- Makes, removes or renames a name in the directory at `path`.
  function names(self, tree: Tree, path: string, message: Message)
    local kind, tag = message.type, message.tag
    local name, to = message:str(2), message:str(4)
    local target = if kind == ninep.Trenameat then self.lanes[message:int(3)] else nil end
    local target_path = if target ~= nil then target.path else nil end
    -- What another user has is no place for a file of this one.
    if kind == ninep.Trenameat and (target_path == nil or target!.tree ~= tree) then
      self:refuse(tag, EBADF)
      return
    end
    if not FileTree.is_name(name) or (kind == ninep.Trenameat and not FileTree.is_name(to)) then
      self:refuse(tag, EINVAL)
      return
    end
    local at = stepped(path, name)!
    local done, why, errno: boolean, string?, integer? = false, nil, nil
    if kind == ninep.Tmkdir then
      done, why, errno = tree:make(at)
    elseif kind == ninep.Tunlinkat then
      done, why, errno = tree:remove(at)
    else
      done, why, errno = tree:rename(at, stepped(target_path!, to)!)
    end
    if not done then
      self:failed(tag, why!, errno!)
    elseif kind == ninep.Tmkdir then
      self:reply(ninep.Rmkdir, tag, { ninep.QTDIR, 0, FileTree.number_of(at) })
    else
      self:reply(if kind == ninep.Tunlinkat then ninep.Runlinkat else ninep.Rrenameat end, tag, {})
    end
  end

  function read_now(self, open: FileTree.Open, message: Message)
    local got, why, errno = open:read(message:int(2), math.min(message:int(3), self.msize - ninep.HEAD))
    if got == nil then
      self:failed(message.tag, why, errno)
    else
      self:reply(ninep.Rread, message.tag, { got })
    end
  end

  --- Answers `request`. Returns false for a read that goes on in a task of its own.
  function answer(self, request: Request): boolean
    local lane, message = request.lane, request.message
    local kind, tag = message.type, message.tag
    if kind == ninep.Tattach then
      self:attach(lane, message)
      return true
    elseif kind == ninep.Twalk then
      self:walk(lane, message)
      return true
    end
    local path, open, tree = lane.path, lane.open, lane.tree
    if path == nil or tree == nil then
      self:refuse(tag, EBADF)
    elseif kind == ninep.Tclunk then
      -- The fid goes even if the close fails, as 9P has it.
      local closed, why, errno = self:shut(lane, true)
      if closed then
        self:reply(ninep.Rclunk, tag, {})
      else
        self:failed(tag, why, errno)
      end
    elseif kind == ninep.Tgetattr then
      self:getattr(lane, tree, path, message)
    elseif kind == ninep.Tlopen then
      self:open(lane, tree, path, message)
    elseif kind == ninep.Tmkdir or kind == ninep.Tunlinkat or kind == ninep.Trenameat then
      self:names(tree, path, message)
    elseif (kind == ninep.Tread or kind == ninep.Twrite) and message:int(2) < 0 then
      if kind == ninep.Twrite and lane.writes_it then lane.lacks = true end
      self:refuse(tag, EINVAL)
    elseif ((kind == ninep.Tread or kind == ninep.Treaddir) and not lane.reads_it) or
        (kind == ninep.Twrite and not lane.writes_it) then
      self:refuse(tag, EBADF)
    elseif open ~= nil and kind == ninep.Treaddir then
      self:readdir(lane, tree, path, message)
    elseif open ~= nil and kind == ninep.Tread then
      if lane.version ~= 0 then
        self:read_now(open, message)
        return true
      end
      request.reading = Poll.spawn(function()
        local _ <close> = Defer.new(function() self:finish(request) end)
        self:read_now(open, message)
      end)
      return false
    elseif open ~= nil and kind == ninep.Twrite then
      local data = message:str(3)
      local wrote, why, errno = open:write(message:int(2), data)
      if wrote then
        self:reply(ninep.Rwrite, tag, { #data })
      else
        self:failed(tag, why, errno)
      end
    elseif kind == ninep.Tfsync then
      local done, why, errno: boolean, string?, integer? = true, nil, nil
      if open ~= nil then done, why, errno = open:sync() end
      if done then
        self:reply(ninep.Rfsync, tag, {})
      else
        self:failed(tag, why!, errno!)
      end
    elseif kind == ninep.Tsetattr and message:int(6) < 0 then
      self:refuse(tag, EINVAL)
    elseif kind == ninep.Tsetattr and (message:int(2) & ninep.SET_SIZE) ~= 0 and open ~= nil then
      -- Linux has the times set with the size. Every time here is now.
      local done, why, errno = open:resize(message:int(6))
      if done then
        self:reply(ninep.Rsetattr, tag, {})
      else
        self:failed(tag, why, errno)
      end
    else
      self:refuse(tag, EOPNOTSUPP)
    end
    return true
  end

  --- Has a task answer the requests on `lane`.
  function begin(self, lane: Lane)
    lane.working = true
    self.ready[#self.ready + 1] = lane
    if self.idle:waiting() > 0 then
      self.idle:notify_one()
    else
      local worker: Worker = { task = nil }
      worker.task = Poll.spawn(function() self:works(worker) end)
    end
  end

  --- Answers the requests on `lane` until there is none. Returns false after one that was flushed: a task that is cancelled
  --- is of no use for the next.
  function work(self, lane: Lane, worker: Worker): boolean
    lane.worker = worker
    local flushed = false
    while true do
      local request = table.remove(lane.queue, 1)
      if request == nil then break end
      lane.request = request
      if self:answer(request) then self:finish(request) end
      lane.request = nil
      if #request.flushes > 0 then
        flushed = true
        break
      end
    end
    lane.worker = nil
    if #lane.queue > 0 then
      self:begin(lane)
      return false
    end
    lane.working = false
    if lane.path == nil and self.lanes[lane.number] == lane then self.lanes[lane.number] = nil end
    return not flushed
  end

  --- Answers one lane after another until the connection ends.
  function works(self, worker: Worker)
    while not self.ended do
      local lane = table.remove(self.ready, 1)
      if lane ~= nil then
        if not self:work(lane, worker) then return end
      elseif self.idle:wait() == nil then
        return
      end
    end
  end

  --- Takes the version that the client asks for, and begins again.
  function agree(self, message: Message)
    -- A reply after this one would have a tag that the client may use again.
    for _, task in ipairs(self:release()) do
      local _, _ = task:join()
    end
    local asked = message:str(2)
    -- A version that begins with one that is known is answered with that one.
    local agreed = if asked == ninep.WORDED then ninep.WORDED
      elseif asked == ninep.VERSION or asked:sub(1, #ninep.VERSION + 1) == ninep.VERSION .. "." then ninep.VERSION
      else "unknown" end
    local msize = math.min(message:int(1), ninep.MSIZE)
    if msize < ninep.LEAST then agreed = "unknown" end
    self.agreed, self.worded, self.msize = agreed ~= "unknown", agreed == ninep.WORDED, math.max(msize, ninep.LEAST)
    self:reply(ninep.Rversion, message.tag, { msize, agreed })
  end

  function flush(self, message: Message)
    local request = self.pending[message:int(1)]
    if request == nil then
      self:reply(ninep.Rflush, message.tag, {})
      return
    end
    request.flushes[#request.flushes + 1] = message.tag
    local lane = request.lane
    local reading, worker = request.reading, lane.worker
    if reading ~= nil then
      reading:cancel()
      return
    elseif lane.request == request then
      local kind = request.message.type
      local task = if worker ~= nil then worker.task else nil end
      local only_looks = kind == ninep.Twalk or kind == ninep.Tread or kind == ninep.Tgetattr or kind == ninep.Treaddir or
        (kind == ninep.Tlopen and (request.message:int(2) & 3) == 0)
      if only_looks and task ~= nil then task:cancel() end
      return
    end
    for i, waiting in ipairs(lane.queue) do
      if waiting == request then
        table.remove(lane.queue, i)
        self:finish(request)
        return
      end
    end
  end

  --- Has `message` answered, after those before it on its fid.
  function take(self, message: Message)
    if message.type == ninep.Tversion then
      self:agree(message)
      return
    elseif not self.agreed then
      self:refuse(message.tag, EPROTO)
      return
    elseif message.type == ninep.Tflush then
      self:flush(message)
      return
    end
    local makes = message.type == ninep.Tattach or message.type == ninep.Twalk
    local number = message:int(if message.type == ninep.Twalk then 2 else 1 end)
    local lane = self.lanes[number]
    if lane == nil then
      if not makes then
        -- One of a type that is not known has no fid here.
        self:refuse(message.tag, if #message.values == 0 then EOPNOTSUPP else EBADF end)
        return
      end
      lane = { number = number, queue = {}, working = false, worker = nil, request = nil, path = nil, root = "/", tree = nil, open = nil, lacks = false, reads_it = false, writes_it = false, version = 0, entries = nil }
      self.lanes[number] = lane
    end
    local request: Request = { message = message, lane = lane, reading = nil, flushes = {} }
    self.pending[message.tag] = request
    lane.queue[#lane.queue + 1] = request
    if not lane.working then
      self:begin(lane)
    end
  end
end

--- The two directions of a connection.
local interface Both is Stream.Reader, Stream.Writer
end

--- Sends the replies of `session` until it ends.
local function sends(session: Session, conn: Stream.Writer)
  while not session.ended do
    if #session.out == 0 then
      if session.news:wait() == nil then return end
    else
      local out = session.out
      session.out = {}
      if conn:write(table.concat(out)) == nil then return end
    end
  end
end

--- Serves the files that `tree_of` gives to one connection until it ends, in a task of [`Poll.run`]. The caller closes the connection.
local function converse(tree_of: TreeOf, conn: Both)
  local session: Session = {
    tree_of = tree_of, trees = {}, msize = ninep.LEAST, agreed = false, worded = false, lanes = {}, pending = {}, out = {},
    news = Poll.notifier(), ready = {}, idle = Poll.notifier(), ended = false,
  }
  local _ <close> = Defer.new(function()
    session.ended = true
    session.news:notify_all()
    session.idle:notify_all()
    local _ = session:release()
  end)
  local _ = Poll.spawn(function() sends(session, conn) end)
  local frames = ninep.frames()
  while true do
    local message = frames:next(session.msize)
    if message == nil then return end
    if message ~= false then
      session:take(message)
    else
      local data = conn:read()
      if data == nil or data == false then return end
      frames:feed(data)
    end
  end
end

--- What serves a tree. Close it to stop.
local class Served
  listener: Net.Acceptor
  tasks: mut {Poll.Task: boolean}
  mut closed: boolean

  --- Takes no more connections, and ends each one.
  function close(self)
    if self.closed then return end
    self.closed = true
    for task in pairs(self.tasks) do
      task:cancel()
    end
    local _, _ = self.listener:close()
  end

  function __close(self)
    self:close()
  end

  function spawn(self, does: function())
    local task: Poll.Task? = nil
    local one = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local mine = task
        if mine ~= nil then self.tasks[mine] = nil end
      end)
      does()
    end)
    task = one
    self.tasks[one] = true
  end
end

local record ninep_server
  --- The most connections that are served at once, in all and for one address of a peer, nil for no limit. [`on_error`] is
  --- called for each connection that a limit closes, and with the error that `trees_of` raised.
  record Options
    connections?: integer
    connections_each?: integer
    on_error: function(trouble: string)
  end

  type Served = Served
  type Both = Both
  type TreeOf = TreeOf
  answer: function(tree_of: TreeOf, conn: Both)
end

ninep_server.answer = converse

--- Serves to each connection of `listener` the files that `trees_of` gives for it, in tasks of [`Poll.run`], until it is
--- closed. If `trees_of` returns nil, the connection is closed.
function ninep_server.serve(trees_of: function(conn: Net.Conn): TreeOf?, listener: Net.Acceptor, options: ninep_server.Options): Served
  local served: Served = { listener = listener, tasks = {}, closed = false }
  local most, most_each = options.connections or math.maxinteger, options.connections_each or math.maxinteger
  local open = 0
  local of_each: mut {string: integer} = {}
  served:spawn(function()
    while true do
      local conn, trouble = listener:accept()
      if conn ~= nil then
        local peer = conn:peer()
        local host = if peer ~= nil then peer.host or "" else "" end
        local its = of_each[host] or 0
        if open >= most or its >= most_each then
          local _, _ = conn:close()
          options.on_error(("a connection from %s is closed: %d are open, %d of them from there"):format(
            if host == "" then "a peer with no address" else host end, open, its))
          continue
        end
        open, of_each[host] = open + 1, its + 1
        served:spawn(function()
          local _ <close> = Defer.new(function()
            local left = of_each[host]! - 1
            open = open - 1
            if left > 0 then of_each[host] = left else of_each[host] = nil end
            local _, _ = conn:close()
          end)
          local tree_of: TreeOf? = nil
          local ran, raised = pcall(function() tree_of = trees_of(conn) end)
          local its_files = tree_of
          if not ran then
            -- A close cancels the waits of `trees_of`, which is no trouble.
            if not served.closed then options.on_error(tostring(raised)) end
          elseif its_files ~= nil then
            converse(its_files, conn)
          end
        end)
      elseif trouble.kind == "closed" or trouble.kind == "cancelled" or Clock.sleep(Clock.ms(20)) == nil then
        -- Any other trouble, such as no descriptor left, may pass.
        return
      end
    end
  end)
  return served
end

return ninep_server
