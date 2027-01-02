--- Internal: serves a tree of files ([`./internal/cosmic/file_tree.tl`]) to each connection of a listener, in 9P2000.L
--- or plain 9P2000, as the client asks ([`./internal/cosmic/ninep.tl`]). [`./internal/cosmic/ninep_client.tl`] is one other
--- end, and any client of either is another.
---
--- The requests on one fid are answered in their order, so a client can send a walk, an open and a read together. Those on
--- other fids are answered meanwhile. A read of a file that can hold more later has a task of its own: it can wait for as
--- long as the file has nothing, and a write to the same fid or a Tclunk does not wait for it. A Tflush cancels what only
--- looks or reads. Any other request goes on to its end, as a change is never left half made.
---
--- The attach name is the path of the directory that the client has as its root, "" for all. Each attach has its own tree, by
--- the name of its user. What a session opened goes
--- with its connection. There is no Tauth. A program makes, removes and renames only what the tree lets it, and a link is never
--- followed here: the client reads it, and walks on by itself.

local connections = require("internal.cosmic.connections")
local Defer = require("cosmic.defer")
local FileTree = require("internal.cosmic.file_tree")
local type Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_parts = require("internal.cosmic.ninep_parts")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local type Message = ninep.Message
local type Tree = FileTree.Tree

--- Linux's errnos that a reply needs.
local EPERM <const>, ENOENT <const>, EINTR <const>, EIO <const>, EBADF <const>, ENOTDIR <const>, EINVAL <const>, ENAMETOOLONG <const>, ELOOP <const>, EPROTO <const>, EOPNOTSUPP <const> = 1, 2, 4, 5, 9, 20, 22, 36, 40, 71, 95

--- The words of ENOENT for a plain client. The programs of Plan 9 and Inferno look for these words: Inferno's shell goes on to
--- its next directory of programs at them alone.
local NOT_THERE <const> = "file does not exist"

--- What a plain client is told that wants a file to go with its close.
local NO_ORCLOSE <const> = "a file is not removed by its close here"

--- From this many bytes on, the data of a read is written by itself. Shorter data is joined with what is sent beside it: one
--- more write costs more than the copy.
local LONG <const> = 1 << 16

--- While more bytes of replies than this wait for the client to read them, its next requests wait too.
local MOST_UNSENT <const> = 4 << 20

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
  --- The numbers of both files on a disk, where the fid stays with its file as that is moved; nil for any other tree.
  mut id?: integer
  mut root_id?: integer
  --- Whether its last walk ended at a link.
  mut is_link: boolean
  --- The files for the user that its attach named; nil before that.
  mut tree?: Tree
  --- The name of that user.
  mut user: string
  mut open?: FileTree.Open
  --- Whether the client said that what it wrote is a part, by a write at an offset below 0.
  mut lacks: boolean
  --- Whether it was opened to be read, and to be written.
  mut reads_it: boolean
  mut writes_it: boolean
  --- The version in the qid of the open file: 0 for one that is not steady ([`FileTree.Look`]).
  mut version: integer
  --- Whether no read of the open file waits, so that the lane can answer it.
  mut prompt: boolean
  --- The bytes that the reads which go on ask for, and held by the next one until these are few enough: all can have their bytes at
  --- once, and then hold that much memory.
  mut coming: integer
  mut turn?: Poll.Lock
  --- The count of changes that its last Rnews told of.
  mut seen: integer
  --- The entries of an open directory, made at its first Treaddir.
  mut entries?: {ninep.Entry}
  --- The stats of an open directory, made at a plain client's read at 0, how many of them it has, and their bytes.
  mut stats: {string}
  mut stats_read: integer
  mut stats_bytes: integer
end

--- The version of the last steady file that was opened: each can hold other bytes than the one before.
local last_version = 0

--- Returns the qid of the file at `path`.
local function qid_of(path: string, look: FileTree.Look, version?: integer): ninep.Qid
  return {
    type = if look.kind == "dir" then ninep.QTDIR elseif look.kind == "link" then ninep.QTSYMLINK else 0 end,
    version = version or 0,
    path = look.id or FileTree.number_of(path),
  }
end

--- The bits of each kind of file in a mode of Linux, and its number in an entry of a directory.
local KINDS <const>: {FileTree.Kind: integer} = { dir = ninep.S_IFDIR, file = ninep.S_IFREG, link = ninep.S_IFLNK }
local ENTRIES <const>: {FileTree.Kind: integer} = { dir = ninep.DT_DIR, file = ninep.DT_REG, link = ninep.DT_LNK }

--- Returns when `look` says that the file changed last, in nanoseconds since 1970.
local function changed_at(look: FileTree.Look): integer
  return look.modified or (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
end

--- The most bytes of a user's name in a stat. A stat holds the name three times, and has to fit in a message.
local USER_BYTES <const> = 255
--- The most limits that one connection begins with, and their most bytes.
local MOST_LIMITS <const>, MOST_LIMIT_BYTES <const> = 64, 1 << 20

--- Returns the stat of a file with the qid `qid` that is as `look` says, by the name `name`, for a client of the user
--- `user`.
local function stat_of(name: string, qid: ninep.Qid, look: FileTree.Look, user: string): string
  local seconds = math.min(math.max(changed_at(look) // 1000000000, 0), 0xfffffffe)
  local kind = if look.kind == "dir" then ninep.DMDIR elseif look.grows == true then ninep.DMAPPEND else 0 end
  local owner = user:sub(1, USER_BYTES)
  return ninep.stat({
    type = 0, dev = 0, qid = qid, mode = kind | look.mode,
    atime = seconds, mtime = seconds, length = if look.kind == "dir" then 0 else look.size end,
    name = name, uid = owner, gid = owner, muid = owner,
  })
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

--- Returns what an open with Linux's `flags` asks for.
local function how_of(flags: integer): FileTree.How
  local access = flags & 3
  return {
    reads = access ~= ninep.O_WRONLY,
    writes = access ~= 0,
    appends = (flags & ninep.O_APPEND) ~= 0,
    empties = (flags & ninep.O_TRUNC) ~= 0,
  }
end

--- Whether `path` is below the directory `root`, and is not that itself.
local function lies_below(path: string, root: string): boolean
  return path ~= root and (root == "/" or path:sub(1, #root + 1) == root .. "/")
end

--- Returns those of `changes` that reach what is below `root`, as who has that as the root sees them.
local function below(changes: {FileTree.Change}, root: string): {FileTree.Change}
  if root == "/" then return changes end
  local seen: mut {FileTree.Change} = {}
  for _, change in ipairs(changes) do
    if lies_below(change.path, root) then
      seen[#seen + 1] = { path = change.path:sub(#root + 1), what = change.what }
    elseif change.path == root then
      seen[#seen + 1] = { path = "/", what = change.what }
    elseif change.what == "name" and lies_below(root, change.path) then
      seen[#seen + 1] = { path = "/", what = "name" }
    elseif change.what == "folder" and FileTree.parent_of(root) == change.path then
      seen[#seen + 1] = { path = "/", what = "file" }
    end
  end
  return seen
end

--- Returns the files for the user of an attach.
local type TreeOf = function(user: string): Tree

--- What one connection has open.
local class Session
  tree_of: TreeOf
  --- The directory of those files that is the root of the connection.
  folder: string
  --- What it gave, by user.
  trees: mut {string: Tree}
  mut msize: integer
  --- Whether a version was agreed on, and whether a failure goes with its words.
  mut agreed: boolean
  mut worded: boolean
  --- Whether the version is plain 9P2000.
  mut plain: boolean
  mut lanes: mut {integer: Lane}
  --- The requests with no reply yet, by tag.
  mut pending: mut {integer: Request}
  --- The replies that the writer is to send, and where it waits for them.
  mut out: mut {string}
  news: Poll.Notifier
  --- The bytes of the replies that are not sent yet, and where requests wait until there are few enough.
  mut unsent: integer
  room: Poll.Notifier
  --- Whether no reply can be sent any more. What the client sent before is still done.
  mut deaf: boolean
  --- The lanes with requests that no task answers yet, and the tasks that wait for one. A task is kept for the next lane:
  --- to make one costs more than a small request.
  ready: mut {Lane}
  idle: Poll.Notifier
  mut ended: boolean

  --- Returns the qid of the file at `path`. A plain client sees in it that a file only grows.
  function qid_of(self, path: string, look: FileTree.Look, version?: integer): ninep.Qid
    local qid = qid_of(path, look, version)
    if not self.plain or look.grows ~= true then return qid end
    return { type = qid.type | ninep.QTAPPEND, version = qid.version, path = qid.path }
  end

  function say(self, frame: string)
    if self.deaf then return end
    self.out[#self.out + 1] = frame
    self.unsent = self.unsent + #frame
    self.news:notify_one()
  end

  --- Counts `bytes` of the replies as sent.
  function sent(self, bytes: integer)
    self.unsent = self.unsent - bytes
    if self.unsent <= MOST_UNSENT then self.room:notify_all() end
  end

  --- Waits while the client leaves too many replies unread. A client that reads none would otherwise fill the memory.
  function wait_for_room(self)
    while self.unsent > MOST_UNSENT and not self.ended and not self.deaf do
      if self.room:wait() == nil then return end
    end
  end

  --- Calls `read` for a read of `count` bytes on `lane`, once those before it leave room for it.
  function in_turn(self, lane: Lane, count: integer, read: function())
    local turn = lane.turn or Poll.lock("a file is read outside a task")
    lane.turn = turn
    if turn:acquire() == nil then return end
    do
      local _ <close> = Defer.new(function() turn:release() end)
      while lane.coming > 0 and lane.coming + count > MOST_UNSENT do
        if self.room:wait() == nil then return end
      end
      lane.coming = lane.coming + count
    end
    local _ <close> = Defer.new(function()
      lane.coming = lane.coming - count
      self.room:notify_all()
    end)
    self:wait_for_room()
    read()
  end

  function reply(self, kind: integer, tag: integer, values: {ninep.Value})
    self:say(ninep.encode(kind, tag, values, self.plain))
  end

  --- Refuses the request `tag` with Linux's errno `ecode`.
  function refuse(self, tag: integer, ecode: integer, why?: string)
    if self.plain then
      local words = why or sys.errno_message(ninep.from_linux(ecode))
      if ecode == ENOENT and words == sys.errno_message(sys.ENOENT) then words = NOT_THERE end
      self:reply(ninep.Rerror, tag, { words:sub(1, 1024) })
    elseif self.worded then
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
    lane.stats, lane.stats_read, lane.stats_bytes = {}, 0, 0
    lane.reads_it, lane.writes_it, lane.turn = false, false, nil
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
      local kind = if now ~= nil then now.message.type else 0 end
      if kind == ninep.Tclunk or (first ~= nil and first.message.type == ninep.Tclunk and kind ~= ninep.Twrite) then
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

  --- Has the paths of `lane` be those that its files have now.
  function locate(self, lane: Lane): (true) | (false, string, integer)
    local tree = lane.tree
    local disk = if tree ~= nil then tree.disk else nil end
    if disk == nil or disk.path_of == nil or lane.path == nil then return true end
    local id, root_id = lane.id, lane.root_id
    if id ~= nil then
      local path, why, errno = disk:path_of(id)
      if path == nil then return false, why, errno end
      lane.path = path
    end
    if root_id ~= nil then
      local root, why, errno = disk:path_of(root_id)
      if root == nil then return false, why, errno end
      lane.root = root
    end
    return true
  end

  function walk(self, lane: Lane, message: Message)
    local from = self.lanes[message:int(1)]
    if from ~= nil then
      local located, why, errno = self:locate(from)
      if not located then
        self:failed(message.tag, why, errno)
        return
      end
    end
    local path = if from ~= nil then from.path else nil end
    local tree = if from ~= nil then from.tree else nil end
    if from == nil or path == nil or tree == nil or (from ~= lane and lane.path ~= nil) or (from == lane and lane.open ~= nil) then
      self:refuse(message.tag, EBADF)
      return
    end
    local qids: mut {ninep.Qid} = {}
    local id, is_link = from.id, from.is_link
    for _, name in ipairs(message.names) do
      -- A file that was moved out of the root has no directory above it here.
      local top = name == ".." and not lies_below(path, from.root)
      local step = if top then path else stepped(path, name) end
      local look, why, errno: FileTree.Look?, string?, integer? = nil, "", sys.EINVAL
      if step ~= nil and is_link and name ~= ".." then
        -- The client follows a link by itself.
        why, errno = sys.errno_message(sys.ENOENT), sys.ENOENT
      elseif step ~= nil then
        look, why, errno = tree:look(step)
      end
      if look == nil then
        -- The names that are there say how far it came. A client that hears words hears why instead, but where nothing is
        -- there: then the names tell it if the directory is, also where there are none.
        if if self.worded then errno ~= sys.ENOENT else #qids == 0 end then
          self:failed(message.tag, why!, errno!)
        else
          self:say(ninep.walked(message.tag, qids))
        end
        return
      end
      local qid = self:qid_of(step!, look)
      qids[#qids + 1], path, id, is_link = qid, step!, look.id, look.kind == "link"
    end
    lane.path, lane.root, lane.tree, lane.user = path, from.root, tree, from.user
    lane.id, lane.root_id, lane.is_link = id, from.root_id, is_link
    self:say(ninep.walked(message.tag, qids))
  end

  function attach(self, lane: Lane, message: Message)
    -- Nothing here signs in, so there is no fid of a sign-in.
    if lane.path ~= nil or message:int(2) ~= ninep.NOFID then
      self:refuse(message.tag, EBADF)
      return
    end
    local path = self.folder
    for name in message:str(4):gmatch("[^/]+") do
      -- As in a walk, nothing is above the root.
      local step = if name == ".." and path == self.folder then path else stepped(path, name) end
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
    lane.path, lane.root, lane.tree, lane.user = path, path, tree, user
    lane.id, lane.root_id, lane.is_link = look.id, look.id, false
    local qid = self:qid_of(path, look)
    self:reply(ninep.Rattach, message.tag, { qid.type, qid.version, qid.path })
  end

  function open(self, lane: Lane, tree: Tree, path: string, message: Message)
    if lane.open ~= nil then
      self:refuse(message.tag, EBADF)
      return
    end
    local flags = message:int(2)
    if (flags & ninep.O_DIRECTORY) ~= 0 then
      -- A program that asks for names opens no file.
      local there, there_why, there_errno = tree:look(path)
      if there == nil then
        self:failed(message.tag, there_why, there_errno)
        return
      elseif there.kind ~= "dir" then
        self:refuse(message.tag, if there.kind == "link" then ELOOP else ENOTDIR end)
        return
      end
    end
    self:opens(lane, tree, path, how_of(flags), message)
  end

  --- Opens the file at `path` as `how` says, and answers `message`, whose reply has the next type.
  function opens(self, lane: Lane, tree: Tree, path: string, how: FileTree.How, message: Message)
    local open, why, errno = tree:open(path, how)
    if open == nil then
      self:failed(message.tag, why, errno)
    else
      self:opened(lane, path, open, how, message)
    end
  end

  --- Makes a file in the directory of `lane`, which then stands for it, open. Without O_EXCL, one that is there is opened.
  function create_file(self, lane: Lane, disk: FileTree.Disk, path: string, message: Message)
    local name, flags = message:str(2), message:int(3)
    if lane.open ~= nil then
      self:refuse(message.tag, EBADF)
      return
    elseif not FileTree.is_name(name) then
      self:refuse(message.tag, EINVAL)
      return
    end
    local at, how = stepped(path, name)!, how_of(flags)
    local open, why, errno = disk:create(at, how, message:int(4) & 0xfff, (flags & ninep.O_EXCL) ~= 0)
    if open == nil then
      self:failed(message.tag, why, errno)
      return
    end
    self:opened(lane, at, open, how, message)
    if lane.open ~= nil then lane.path = at end
  end

  --- Has `lane` stand for `open`, the file at `path`, and answers `message`.
  function opened(self, lane: Lane, path: string, open: FileTree.Open, how: FileTree.How, message: Message)
    local look, look_why, look_errno = open:look()
    if look == nil or self.lanes[lane.number] ~= lane then
      local _, _ = open:close(false)
      if look == nil then self:failed(message.tag, look_why, look_errno) end
      return
    end
    if look.steady then last_version = last_version % 0xffffffff + 1 end
    lane.reads_it, lane.writes_it = how.reads, how.writes
    lane.open, lane.version = open, if look.steady then last_version else 0 end
    lane.prompt = look.steady or look.on_disk == true
    lane.id = look.id
    local qid = self:qid_of(path, look, lane.version)
    self:reply(message.type + 1, message.tag, { qid.type, qid.version, qid.path, self.msize - ninep.HEAD })
  end

  --- Returns the look of the lane's open file, or of `path` if no file is open. If the look fails, answers `message` with
  --- the reason and returns nil.
  function looked(self, lane: Lane, tree: Tree, path: string, message: Message): FileTree.Look?
    local open = lane.open
    local look, why, errno: FileTree.Look?, string?, integer? = nil, nil, nil
    if open ~= nil then
      look, why, errno = open:look()
    else
      look, why, errno = tree:look(path)
    end
    if look == nil then self:failed(message.tag, why!, errno!) end
    return look
  end

  function getattr(self, lane: Lane, tree: Tree, path: string, message: Message)
    local look = self:looked(lane, tree, path, message)
    if look == nil then return end
    local qid = self:qid_of(path, look, if lane.open ~= nil then lane.version else 0 end)
    local now = changed_at(look)
    local seconds, ns = now // 1000000000, now % 1000000000
    local changed = look.changed or now
    self:reply(ninep.Rgetattr, message.tag, {
      ninep.GETATTR_BASIC, qid.type, qid.version, qid.path,
      KINDS[look.kind]! | look.mode, sys.geteuid(), sys.getegid(),
      if look.nameless == true then 0 elseif look.kind == "dir" then 2 else 1 end, 0, look.size, 4096, look.size // 512 + (if look.size % 512 > 0 then 1 else 0 end),
      seconds, ns, seconds, ns, changed // 1000000000, changed % 1000000000, 0, 0, if look.on_disk == true then if look.untold == true then ninep.UNTOLD else ninep.ON_DISK end elseif look.steady then ninep.STEADY else 0 end, 0,
    })
  end

  --- Opens as a plain client asks. A file that only grows is never emptied, as 9P2000 has it.
  function plain_open(self, lane: Lane, tree: Tree, path: string, message: Message)
    local mode = message:int(2)
    local access = mode & 3
    if lane.open ~= nil then
      self:refuse(message.tag, EBADF)
      return
    elseif (mode & ninep.ORCLOSE) ~= 0 then
      self:refuse(message.tag, EOPNOTSUPP, NO_ORCLOSE)
      return
    end
    local writes, empties = access == 1 or access == 2, (mode & ninep.OTRUNC) ~= 0
    if empties and not writes then
      self:refuse(message.tag, EINVAL, "only an open that writes can empty a file")
      return
    end
    local only_grows = false
    if writes then
      local look, why, errno = tree:look(path)
      if look == nil then
        self:failed(message.tag, why, errno)
        return
      end
      only_grows = look.grows == true
    end
    self:opens(lane, tree, path, {
      reads = access ~= 1, writes = writes, appends = only_grows, empties = empties and not only_grows,
    }, message)
  end

  --- Makes a file or a directory in the directory of `lane`, which then stands for it, open. Only a disk has files made. Its
  --- bits are masked by those of the directory as open(5) of Plan 9 says: the read and write bits of a file, all of a directory.
  function create(self, lane: Lane, tree: Tree, path: string, message: Message)
    local name, tag, disk = message:str(2), message.tag, tree.disk
    local bits, mode = message:int(3), message:int(4)
    local is_dir, access = (bits & ninep.DMDIR) ~= 0, mode & 3
    if lane.open ~= nil then
      self:refuse(tag, EBADF)
      return
    elseif not FileTree.is_name(name) or (is_dir and mode ~= 0) then
      self:refuse(tag, EINVAL)
      return
    elseif not is_dir and disk == nil then
      self:refuse(tag, EOPNOTSUPP, "no file is made here")
      return
    elseif (mode & ninep.ORCLOSE) ~= 0 then
      self:refuse(tag, EOPNOTSUPP, NO_ORCLOSE)
      return
    elseif (bits & ~(ninep.DMDIR | 0x1ff)) ~= 0 then
      self:refuse(tag, EOPNOTSUPP, "a file is made with permission bits alone here")
      return
    end
    local at = stepped(path, name)!
    local permits = bits & 0x1ff
    if disk ~= nil then
      local look, look_why, look_errno = disk:look(path)
      if look == nil then
        self:failed(tag, look_why, look_errno)
        return
      end
      local given = if is_dir then 0x1ff else 0x1b6 end
      permits = permits & (~given | look.mode)
    end
    local how: FileTree.How = {
      reads = is_dir or access ~= 1, writes = not is_dir and (access == 1 or access == 2), appends = false, empties = false,
    }
    if disk ~= nil and not is_dir then
      -- A file that is there is refused: a client empties that one by an open.
      local open, why, errno = disk:create(at, how, permits, true)
      if open == nil then
        self:failed(tag, why, errno)
        return
      end
      self:opened(lane, at, open, how, message)
    else
      local done, why, errno: boolean, string?, integer? = true, nil, nil
      if disk ~= nil then
        done, why, errno = disk:make_directory(at, permits)
      else
        done, why, errno = tree:make(at)
      end
      if not done then
        self:failed(tag, why!, errno!)
        return
      end
      self:opens(lane, tree, at, how, message)
    end
    if lane.open ~= nil then lane.path = at end
  end

  --- Removes the file of `lane`. The fid goes even if the file stays.
  function remove(self, lane: Lane, tree: Tree, path: string, message: Message)
    local is_root = path == lane.root
    local _, _ = self:shut(lane, false)
    if is_root then
      self:refuse(message.tag, EINVAL)
      return
    end
    local done, why, errno = tree:remove(path)
    if done then
      self:reply(ninep.Rremove, message.tag, {})
    else
      self:failed(message.tag, why, errno)
    end
  end

  function stat(self, lane: Lane, tree: Tree, path: string, message: Message)
    local look = self:looked(lane, tree, path, message)
    if look == nil then return end
    local name = if path == lane.root then "/" else FileTree.name_of(path) end
    local qid = self:qid_of(path, look, if lane.open ~= nil then lane.version else 0 end)
    self:reply(ninep.Rstat, message.tag, { stat_of(name, qid, look, lane.user) })
  end

  --- Gives the file of `lane` a new name or size, or, on a disk, new permission bits and a time. One that changes none has the
  --- program take what was written.
  function wstat(self, lane: Lane, tree: Tree, path: string, message: Message)
    local tag = message.tag
    local stats = ninep.stats(message:str(2))
    local stat = if stats ~= nil and #stats == 1 then stats[1] else nil end
    if stat == nil then
      self:refuse(tag, EINVAL)
      return
    end
    local open = lane.open
    local name, length = stat.name, stat.length
    local renames = name ~= "" and name ~= (if path == lane.root then "/" else FileTree.name_of(path) end)
    local stays = stat.type == 0xffff and stat.dev == 0xffffffff and stat.qid.type == 0xff and
      stat.qid.version == 0xffffffff and stat.qid.path == -1 and stat.atime == 0xffffffff and stat.uid == "" and
      stat.gid == "" and stat.muid == ""
    local disk = tree.disk
    local mode = if stat.mode ~= 0xffffffff then stat.mode else nil end
    local modified = if stat.mtime ~= 0xffffffff then FileTree.time(stat.mtime, 0) else nil end
    local sets = mode ~= nil or modified ~= nil
    local done, why, errno: boolean, string?, integer? = true, nil, nil
    if not stays or (sets and disk == nil) or (renames and length ~= -1) or (sets and (renames or length ~= -1)) then
      -- All changes of a Twstat are made, or none.
      self:refuse(tag, EOPNOTSUPP, if disk == nil then "only the name or the size of a file can change, one at a time"
        else "only the name, the size, or the mode and the time of a file can change, one of these at a time" end)
      return
    elseif sets and disk ~= nil then
      if mode ~= nil then
        local look, look_why, look_errno: FileTree.Look?, string?, integer? = nil, nil, nil
        if open ~= nil then
          look, look_why, look_errno = open:look()
        else
          look, look_why, look_errno = disk:look(path)
        end
        if look == nil then
          self:failed(tag, look_why!, look_errno!)
          return
        elseif (mode & ~0x1ff) ~= (if look.kind == "dir" then ninep.DMDIR else 0 end) then
          self:refuse(tag, EOPNOTSUPP, "only the permission bits of a mode can change")
          return
        end
      end
      local bits = if mode ~= nil then mode & 0x1ff else nil end
      if open ~= nil and open.set ~= nil then
        done, why, errno = open:set(bits, modified)
      else
        done, why, errno = disk:set(path, bits, modified)
      end
    elseif renames then
      local located, located_why, located_errno = self:locate(lane)
      if not located then
        self:failed(tag, located_why, located_errno)
        return
      elseif path == lane.root or not FileTree.is_name(name) then
        self:refuse(tag, EINVAL)
        return
      end
      local to = stepped(FileTree.parent_of(path), name)!
      local there, there_why, there_errno = tree:look(to)
      if there ~= nil then
        self:failed(tag, sys.errno_message(sys.EEXIST), sys.EEXIST)
        return
      elseif there_errno ~= sys.ENOENT then
        -- Something can be there, and the rename would take its place.
        self:failed(tag, there_why, there_errno)
        return
      end
      done, why, errno = tree:rename(path, to)
      if done then lane.path = to end
    elseif length ~= -1 then
      if length < 0 then
        self:refuse(tag, EINVAL)
        return
      elseif open == nil or not lane.writes_it then
        self:refuse(tag, EBADF, "the size changes only through a file that is open to be written")
        return
      end
      done, why, errno = open:resize(length)
    elseif open ~= nil then
      done, why, errno = open:sync()
    end
    if done then
      self:reply(ninep.Rwstat, tag, {})
    else
      self:failed(tag, why!, errno!)
    end
  end

  --- Answers a plain client's read of an open directory: whole stats, from its start or from where the last read ended.
  function read_stats(self, lane: Lane, tree: Tree, path: string, message: Message)
    local at = message:int(2)
    if at == 0 then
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
      local made: mut {string} = {}
      for _, name in ipairs(sorted) do
        local its = stepped(path, name)!
        -- A name whose look fails is left out, as `list` does.
        local look, _, _ = tree:look(its)
        if look ~= nil then
          made[#made + 1] = stat_of(name, self:qid_of(its, look), look, lane.user)
        end
      end
      lane.stats, lane.stats_read, lane.stats_bytes = made, 0, 0
    elseif at ~= lane.stats_bytes then
      self:refuse(message.tag, EINVAL, "a directory is read from its start, or from where the last read ended")
      return
    end
    local room = math.min(message:int(3), self.msize - ninep.HEAD)
    local parts: mut {string} = {}
    local used = 0
    for i = lane.stats_read + 1, #lane.stats do
      local stat = lane.stats[i]!
      if used + #stat > room then
        if used == 0 then
          self:refuse(message.tag, EINVAL, "the read is too short for the next name of the directory")
          return
        end
        break
      end
      parts[#parts + 1] = stat
      used = used + #stat
    end
    lane.stats_read, lane.stats_bytes = lane.stats_read + #parts, lane.stats_bytes + used
    self:reply(ninep.Rread, message.tag, { table.concat(parts) })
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
        local its = names[name]!
        made[i] = {
          qid = qid_of(stepped(path, name) or name, { kind = its, mode = 0, size = 0, steady = false }),
          offset = i, type = ENTRIES[its]!, name = name,
        }
      end
      lane.entries = made
      entries = made
    end
    local room = math.min(message:int(3), self.msize - ninep.HEAD)
    local parts: mut {string} = {}
    local used = 0
    for i = math.min(math.max(message:int(2), 0), #entries) + 1, #entries do
      local packed = ninep.entry(entries[i]!)
      if used + #packed > room then break end
      parts[#parts + 1] = packed
      used = used + #packed
    end
    self:reply(ninep.Rreaddir, message.tag, { table.concat(parts) })
  end

  --- Makes, removes or renames a name in the directory at `path`. Only a disk has links and modes, and checks whether the
  --- name that it removes is a file or a directory.
  function names(self, tree: Tree, path: string, message: Message)
    local kind, tag = message.type, message.tag
    local name, to = message:str(2), message:str(4)
    local renames = kind == ninep.Trenameat or kind == ninep.Trenamenew
    local target = if renames then self.lanes[message:int(3)] else nil end
    if target ~= nil then
      local located, located_why, located_errno = self:locate(target)
      if not located then
        self:failed(tag, located_why, located_errno)
        return
      end
    end
    local target_path = if target ~= nil then target.path else nil end
    -- What another user has is no place for a file of this one.
    if renames and (target_path == nil or target!.tree ~= tree) then
      self:refuse(tag, EBADF)
      return
    end
    if not FileTree.is_name(name) or (renames and not FileTree.is_name(to)) then
      self:refuse(tag, EINVAL)
      return
    end
    local disk = tree.disk
    if (kind == ninep.Tsymlink or kind == ninep.Trenamenew or kind == ninep.Tstore) and disk == nil then
      self:refuse(tag, EOPNOTSUPP)
      return
    end
    local at = stepped(path, name)!
    local done, why, errno: boolean, string?, integer? = false, nil, nil
    if kind == ninep.Tsymlink then
      done, why, errno = disk!:link(at, message:str(3))
    elseif kind == ninep.Tstore then
      done, why, errno = disk!:store(at, message:int(3) & 0xfff, message:str(5), (message:int(4) & ninep.STORE_KEPT) ~= 0)
    elseif kind == ninep.Tmkdir and disk ~= nil then
      done, why, errno = disk:make_directory(at, message:int(3) & 0xfff)
    elseif kind == ninep.Tmkdir then
      done, why, errno = tree:make(at)
    elseif kind == ninep.Tunlinkat and disk ~= nil then
      local flags = message:int(3)
      done, why, errno = disk:take_away(at, if (flags & ninep.REMOVE_TREE) ~= 0 then "tree" elseif (flags & ninep.REMOVE_DIR) ~= 0 then "dir" else "file" end)
    elseif kind == ninep.Tunlinkat then
      done, why, errno = tree:remove(at)
    elseif kind == ninep.Trenamenew then
      done, why, errno = disk!:rename_new(at, stepped(target_path!, to)!)
    else
      done, why, errno = tree:rename(at, stepped(target_path!, to)!)
    end
    if not done then
      self:failed(tag, why!, errno!)
    elseif kind == ninep.Tmkdir or kind == ninep.Tsymlink then
      -- On a disk the number is that of the file.
      local look: FileTree.Look? = nil
      if disk ~= nil then
        local made, _, _ = disk:look(at)
        look = made
      end
      local qid = qid_of(at, look or { kind = if kind == ninep.Tmkdir then "dir" else "link" end, mode = 0, size = 0, steady = false })
      self:reply(kind + 1, tag, { qid.type, qid.version, qid.path })
    else
      self:reply(kind + 1, tag, {})
    end
  end

  --- Answers the Treadlink `message` with `path`, if that fits in a message.
  function give_path(self, message: Message, path: string)
    if #path > math.min(0xffff, self.msize - ninep.HEAD) then
      self:refuse(message.tag, ENAMETOOLONG)
    else
      self:reply(ninep.Rreadlink, message.tag, { path })
    end
  end

  --- Gives what the link at `path` leads to. One of cosmic's clients gets the path, from its root, of a file that is open on a
  --- disk.
  function readlink(self, lane: Lane, tree: Tree, path: string, message: Message)
    if lane.open ~= nil and lane.id ~= nil and self.worded then
      local root = if lane.root == "/" then "" else lane.root end
      if path ~= lane.root and not lies_below(path, lane.root) then
        self:refuse(message.tag, ENOENT)
      else
        self:give_path(message, if path == lane.root then "/" else path:sub(#root + 1) end)
      end
      return
    end
    local look, why, errno = tree:look(path)
    if look == nil then
      self:failed(message.tag, why, errno)
    elseif look.kind ~= "link" then
      self:refuse(message.tag, EINVAL)
    else
      self:give_path(message, look.target or "")
    end
  end

  --- Sets the size, the mode or the time of the file of `lane`. A change of the owner is refused.
  function setattr(self, lane: Lane, tree: Tree, path: string, message: Message)
    local tag, what, open, disk = message.tag, message:int(2), lane.open, tree.disk
    local function sets(bit: integer): boolean return (what & bit) ~= 0 end
    local resizes = sets(ninep.SET_SIZE)
    local mode = if sets(ninep.SET_MODE) then message:int(3) & 0xfff else nil end
    local modified: integer? = nil
    if sets(ninep.SET_MTIME_GIVEN) then
      modified = FileTree.time(message:int(9), message:int(10))
    elseif sets(ninep.SET_MTIME) then
      modified = assert(sys.clock_gettime(sys.CLOCK_REALTIME))
    end
    if resizes and message:int(6) < 0 then
      self:refuse(tag, EINVAL)
      return
    elseif (sets(ninep.SET_UID) and message:int(4) ~= sys.geteuid()) or (sets(ninep.SET_GID) and message:int(5) ~= sys.getegid()) then
      self:refuse(tag, EPERM)
      return
    elseif disk == nil and (open == nil or not resizes) then
      self:refuse(tag, EOPNOTSUPP)
      return
    end
    local done, why, errno: boolean, string?, integer? = true, nil, nil
    -- Linux has the times set with the size. Without a disk, every time is now.
    if resizes and open ~= nil then
      done, why, errno = open:resize(message:int(6))
    elseif resizes then
      -- Linux truncates a file by its name so.
      local one, open_why, open_errno = tree:open(path, { reads = false, writes = true, appends = false, empties = false })
      if one == nil then
        done, why, errno = false, open_why, open_errno
      else
        done, why, errno = one:resize(message:int(6))
        local _, _ = one:close(true)
      end
    end
    if done and disk ~= nil and (mode ~= nil or modified ~= nil) then
      if open ~= nil and open.set ~= nil then
        done, why, errno = open:set(mode, modified)
      else
        done, why, errno = disk:set(path, mode, modified)
      end
    end
    if done then
      self:reply(ninep.Rsetattr, tag, {})
    else
      self:failed(tag, why!, errno!)
    end
  end

  --- Gives the marks of the files that `message` lists, in the same order. Their paths are those of the whole disk.
  function marks(self, disk: FileTree.Disk, message: Message)
    local text, tag = message:str(2), message.tag
    if #text % 9 ~= 0 then
      self:refuse(tag, EINVAL)
      return
    end
    local order, ids: mut {integer}, mut {integer: boolean} = {}, {}
    local at = 1
    while at <= #text do
      local id, whole, after = string.unpack("<i8B", text, at)
      order[#order + 1], ids[id], at = id, whole ~= 0, after
    end
    local marks, why, errno = disk:marks(ids)
    if marks == nil then
      self:failed(tag, why, errno)
      return
    end
    local parts: mut {string} = {}
    for _, id in ipairs(order) do
      local mark = marks[id]!
      parts[#parts + 1] = string.pack("<s4s4", mark.name, mark.state)
    end
    local all = table.concat(parts)
    if #all > self.msize - ninep.HEAD then
      self:refuse(tag, ENAMETOOLONG)
    else
      self:reply(ninep.Rmarks, tag, { all })
    end
  end

  --- Takes or leaves a lock of `open`. The lock is its own, and not that of the process that the message names.
  function lock(self, open: FileTree.Open, message: Message)
    local tag, locks = message.tag, open.locks
    if locks == nil then
      self:refuse(tag, EOPNOTSUPP)
      return
    end
    local kind, start, length = message:int(2), message:int(4), message:int(5)
    local level: integer? = nil
    for one, range in pairs(ninep.DATABASE) do
      if range.kind == kind and range.start == start and range.length == length then level = one end
    end
    local got, why, errno: boolean?, string?, integer? = nil, nil, nil
    if start == 0 and length == 0 and kind <= ninep.LOCK_NONE then
      got, why, errno = locks:lock(if kind == ninep.LOCK_SHARED then "shared" elseif kind == ninep.LOCK_EXCLUSIVE then "exclusive" else "unlock" end)
    elseif level ~= nil then
      got, why, errno = locks:lock_database(level)
    elseif (start == ninep.LOG or start == ninep.LOG + 1) and length == 1 and (kind == ninep.LOCK_EXCLUSIVE or kind == ninep.LOCK_NONE) then
      got, why, errno = locks:lock_log(start - ninep.LOG, kind == ninep.LOCK_EXCLUSIVE)
    else
      self:refuse(tag, EINVAL, "only a whole file is locked, or the bytes that SQLite locks in a database")
      return
    end
    if got == nil then
      self:failed(tag, why!, errno!)
    else
      self:reply(ninep.Rlock, tag, { if got then ninep.LOCK_DONE else ninep.LOCK_BLOCKED end })
    end
  end

  --- Says if another has SQLite's lock RESERVED on `open`, the only lock that is told of.
  function getlock(self, open: FileTree.Open, message: Message)
    local tag, locks, reserved = message.tag, open.locks, ninep.DATABASE[2]!
    if locks == nil then
      self:refuse(tag, EOPNOTSUPP)
      return
    elseif message:int(2) ~= reserved.kind or message:int(3) ~= reserved.start or message:int(4) ~= reserved.length then
      self:refuse(tag, EINVAL, "only SQLite's lock RESERVED is told of")
      return
    end
    local got, why, errno = locks:reserved()
    if got == nil then
      self:failed(tag, why, errno)
    else
      self:reply(ninep.Rgetlock, tag, { if got then reserved.kind else ninep.LOCK_NONE end, reserved.start, reserved.length, 0, "" })
    end
  end

  function read_now(self, open: FileTree.Open, message: Message, at: integer)
    local got, why, errno = open:read(at, math.min(message:int(3), self.msize - ninep.HEAD))
    if got == nil then
      self:failed(message.tag, why, errno)
    elseif #got < LONG then
      self:reply(ninep.Rread, message.tag, { got })
    else
      self:say(ninep.read_head(message.tag, #got))
      self:say(got)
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
    local open = lane.open
    -- An open file can have no path any more, and these are for its bytes. A plain client reads a directory by a Tread.
    local of_open = kind == ninep.Tclunk or kind == ninep.Twrite or kind == ninep.Tfsync or
      (kind == ninep.Tread and not (self.plain and open ~= nil and open.is_dir)) or kind == ninep.Tlock or kind == ninep.Tgetlock or
      (open ~= nil and (kind == ninep.Tgetattr or kind == ninep.Tsetattr))
    if not of_open then
      local located, why, errno = self:locate(lane)
      -- A stat of an open file then has its last name, and `wstat` looks by itself.
      if not located and (open == nil or (kind ~= ninep.Tstat and kind ~= ninep.Twstat)) then
        if kind == ninep.Tremove then local _, _ = self:shut(lane, false) end
        self:failed(tag, why, errno)
        return true
      end
    end
    local path, tree = lane.path, lane.tree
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
    elseif kind == ninep.Topen then
      self:plain_open(lane, tree, path, message)
    elseif kind == ninep.Tcreate then
      self:create(lane, tree, path, message)
    elseif kind == ninep.Tremove then
      self:remove(lane, tree, path, message)
    elseif kind == ninep.Tstat then
      self:stat(lane, tree, path, message)
    elseif kind == ninep.Twstat then
      self:wstat(lane, tree, path, message)
    elseif kind == ninep.Tlcreate and tree.disk ~= nil then
      self:create_file(lane, tree.disk!, path, message)
    elseif kind == ninep.Treadlink then
      self:readlink(lane, tree, path, message)
    elseif kind == ninep.Tsetattr then
      self:setattr(lane, tree, path, message)
    elseif kind == ninep.Tmkdir or kind == ninep.Tsymlink or kind == ninep.Tunlinkat or kind == ninep.Trenameat or
        kind == ninep.Trenamenew or kind == ninep.Tstore then
      self:names(tree, path, message)
    elseif kind == ninep.Tmarks and tree.disk ~= nil and lane.root == "/" then
      self:marks(tree.disk!, message)
    elseif kind == ninep.Tnews and tree.disk ~= nil and tree.disk!.counted ~= nil then
      local disk = tree.disk!
      request.reading = Poll.spawn(function()
        local _ <close> = Defer.new(function() self:finish(request) end)
        if disk.counted == nil then return end
        local count, changes = disk:counted(lane.seen)
        if count == nil then
          self:refuse(tag, if changes == sys.EOPNOTSUPP then EOPNOTSUPP else EINTR end)
        else
          lane.seen = count
          local data = if changes ~= nil then ninep.changes(below(changes, lane.root)) else "" end
          local known = changes ~= nil and #data <= self.msize - ninep.HEAD
          self:reply(ninep.Rnews, tag, { if known then 1 else 0 end, if known then data else "" end })
        end
      end)
      return false
    elseif kind == ninep.Tread and message:int(2) == ninep.BEGINNING and self.worded and open ~= nil and lane.prompt and not open.is_dir and
        lane.reads_it then
      self:read_now(open, message, 0)
    elseif (kind == ninep.Tread or kind == ninep.Twrite) and message:int(2) < 0 then
      if kind == ninep.Twrite and lane.writes_it then lane.lacks = true end
      self:refuse(tag, EINVAL)
    elseif ((kind == ninep.Tread or kind == ninep.Treaddir) and not lane.reads_it) or
        (kind == ninep.Twrite and not lane.writes_it) then
      self:refuse(tag, EBADF)
    elseif open ~= nil and kind == ninep.Treaddir then
      self:readdir(lane, tree, path, message)
    elseif open ~= nil and kind == ninep.Tread and self.plain and open.is_dir then
      self:read_stats(lane, tree, path, message)
    elseif open ~= nil and kind == ninep.Tread then
      if open.asked ~= nil then open:asked(message:int(2)) end
      if lane.prompt then
        self:read_now(open, message, message:int(2))
        return true
      end
      local count = math.min(message:int(3), self.msize)
      request.reading = Poll.spawn(function()
        local _ <close> = Defer.new(function() self:finish(request) end)
        self:in_turn(lane, count, function() self:read_now(open, message, message:int(2)) end)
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
    elseif kind == ninep.Tlock or kind == ninep.Tgetlock then
      if open == nil then
        self:refuse(tag, EBADF)
      elseif kind == ninep.Tlock then
        self:lock(open, message)
      else
        self:getlock(open, message)
      end
    elseif kind == ninep.Tfsync then
      local done, why, errno: boolean, string?, integer? = true, nil, nil
      if open ~= nil then done, why, errno = open:sync() end
      if done then
        self:reply(ninep.Rfsync, tag, {})
      else
        self:failed(tag, why!, errno!)
      end
    else
      self:refuse(tag, EOPNOTSUPP)
    end
    return true
  end

  --- Has a task answer the requests on `lane`. Lanes begin in the order in which their requests came, which
  --- [`./internal/cosmic/command_call.tl`] needs.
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
      local kind = request.message.type
      -- Their replies are short, and what was written is not to be lost if the connection ends meanwhile.
      if kind ~= ninep.Twrite and kind ~= ninep.Tclunk and kind ~= ninep.Tfsync then
        self:wait_for_room()
      end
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
      elseif asked == ninep.PLAIN or asked:sub(1, #ninep.PLAIN + 1) == ninep.PLAIN .. "." then ninep.PLAIN
      else "unknown" end
    local msize = math.min(message:int(1), ninep.MSIZE)
    if msize < ninep.LEAST then agreed = "unknown" end
    self.agreed, self.worded, self.msize = agreed ~= "unknown", agreed == ninep.WORDED, math.max(msize, ninep.LEAST)
    self.plain = agreed == ninep.PLAIN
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
      local access = request.message:int(2) & 3
      local only_looks = kind == ninep.Twalk or kind == ninep.Tread or kind == ninep.Tgetattr or kind == ninep.Treaddir or
        kind == ninep.Tstat or (kind == ninep.Tlopen and access == 0) or (kind == ninep.Topen and (access == 0 or access == 3))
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
    elseif #message.values == 0 then
      -- One of a type that is not known has no fid here.
      self:refuse(message.tag, EOPNOTSUPP)
      return
    end
    -- A wait for a change whose tag another request took would not end with the connection.
    local before = self.pending[message.tag]
    if before ~= nil and before.message.type == ninep.Tnews then
      self:refuse(message.tag, EINVAL)
      return
    end
    local makes = message.type == ninep.Tattach or message.type == ninep.Twalk
    local number = message:int(if message.type == ninep.Twalk then 2 else 1 end)
    local lane = self.lanes[number]
    if lane == nil then
      if not makes then
        self:refuse(message.tag, EBADF)
        return
      end
      lane = { number = number, queue = {}, working = false, worker = nil, request = nil, path = nil, root = "/", id = nil, root_id = nil, is_link = false, tree = nil, user = "", open = nil, lacks = false, reads_it = false, writes_it = false, version = 0, prompt = false, coming = 0, turn = nil, seen = -1, entries = nil, stats = {}, stats_read = 0, stats_bytes = 0 }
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
      local from = 1
      for i, part in ipairs(out) do
        if #part >= LONG then
          local before = if from < i then table.concat(out, "", from, i - 1) else "" end
          if before ~= "" and conn:write(before) == nil then return end
          if conn:write(part) == nil then return end
          session:sent(#before + #part)
          from = i + 1
        end
      end
      if from <= #out then
        local rest = table.concat(out, "", from)
        if conn:write(rest) == nil then return end
        session:sent(#rest)
      end
    end
  end
end

--- Reads the limits that `conn` begins with ([`./internal/cosmic/ninep_parts.tl`]). Returns what gives the files that they
--- leave of those of `tree_of`, and the bytes that came after them; nil if the connection ends first. The paths of a limit
--- begin at `folder`, the root of the connection.
local function limited(tree_of: TreeOf, conn: Both, folder: string): (TreeOf, string) | (nil)
  local held = ""
  local limits: mut {string} = {}
  local total = 0
  while true do
    local size = ninep_parts.size(held)
    if size == nil then return nil end
    if size == 0 then break end
    if size == false then
      local data = conn:read()
      if data == nil or data == false then return nil end
      held = held .. data
    else
      limits[#limits + 1] = held:sub(1, size)
      -- One for each new root that the program is under: a client that sends more wants the memory.
      total = total + size
      if total > MOST_LIMIT_BYTES or #limits > MOST_LIMITS then return nil end
      held = held:sub(size + 1)
    end
  end
  if #limits == 0 then return tree_of, held end
  return function(user: string): Tree
    local tree = tree_of(user)
    for _, limit in ipairs(limits) do
      tree = ninep_parts.limited(tree, limit, folder)
    end
    return tree
  end, held
end

--- Serves the files that `all_of` gives to one connection until it ends, in a task of [`Poll.run`]. The caller closes the connection.
--- If `folder` is given, only those in that directory, an absolute path, which is then the root.
local function converse(all_of: TreeOf, conn: Both, folder?: string)
  local tree_of, begun = limited(all_of, conn, folder or "/")
  if tree_of == nil then return end
  local session: Session = {
    tree_of = tree_of, folder = folder or "/", trees = {}, msize = ninep.LEAST, agreed = false, worded = false, plain = false, lanes = {}, pending = {}, out = {},
    news = Poll.notifier(), unsent = 0, room = Poll.notifier(), deaf = false, ready = {}, idle = Poll.notifier(), ended = false,
  }
  local _ <close> = Defer.new(function()
    session.ended = true
    session.news:notify_all()
    session.idle:notify_all()
    session.room:notify_all()
    local _ = session:release()
  end)
  local _ = Poll.spawn(function()
    sends(session, conn)
    -- Nothing more can be sent, so nobody is to wait for room.
    session.deaf = true
    session.out = {}
    session.room:notify_all()
  end)
  local frames = ninep.frames()
  if begun ~= "" then frames:feed(begun) end
  while true do
    local message = frames:next(session.msize, session.plain)
    if message == nil then return end
    if message ~= false then
      session:wait_for_room()
      session:take(message)
    else
      local data = conn:read()
      if data == nil or data == false then return end
      frames:feed(data)
    end
  end
end

local record ninep_server
  type Options = connections.Options
  type Served = connections.Served
  type Both = Both
  type TreeOf = TreeOf
  answer: function(tree_of: TreeOf, conn: Both, folder?: string)
end

ninep_server.answer = converse

--- Serves to each connection of `listener` the files that `trees_of` gives for it, in tasks of [`Poll.run`], until it is
--- closed. If `trees_of` returns nil or raises, the connection is closed, and `on_error` of `options` gets the error.
--- `folder` is as [`ninep_server.answer`] has it.
function ninep_server.serve(trees_of: function(conn: Net.Conn): TreeOf?, listener: Net.Acceptor, options: ninep_server.Options, folder?: string): connections.Served
  local served: connections.Served? = nil
  local made = connections.serve(listener, function(conn: Net.Conn)
    local tree_of: TreeOf? = nil
    local ran, raised = pcall(function() tree_of = trees_of(conn) end)
    local its_files = tree_of
    if not ran then
      -- A close cancels the waits of `trees_of`, which is no trouble.
      if not served!.closed then options.on_error(tostring(raised)) end
    elseif its_files ~= nil then
      converse(its_files, conn, folder)
    end
  end, options)
  served = made
  return made
end

return ninep_server
