--- Internal: a cache in front of a disk that another program serves ([`Directory.mount`] with `cache`), for a connection that is
--- slow. It is a disk too, so the programs that the mounting program starts share it.
---
--- Only what [`FileTree.Look`] says is on a disk, and not untold, is kept, in memory. All other files, such as those of events, are asked for as
--- they are. What is written goes through at once.
---
--- - A server that tells of its changes ([`FileTree.Disk.hear`]) is asked once for each thing. What it names is forgotten. An
---   answer that came before the notice of a change but is kept after it would be old for good, so each node counts what was
---   forgotten of it ([`Node.turn`]), and an answer counts only for the turn in which it was asked for.
--- - Any other server is asked at each look and list. The bytes of a file are kept for as long as its look stays the same.
---
--- Most of the gain is what is asked for ahead. One miss asks for all that is in that folder. More misses soon after say
--- that a program goes through a tree, and each asks for twice as many folders as the one before.
---
--- Code that cannot wait as a task does, such as a call of SQLite, asks the server itself.

local changes = require("internal.cosmic.changes")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local FileTree = require("internal.cosmic.file_tree")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- The largest file that is read as a whole. Of a longer one, only the pieces of this size are kept that were read.
local LARGEST <const>, PIECE <const> = 1 << 20, 128 << 10

--- The most pieces that one read asks for, as a program reads on from where it ended.
local MOST_PIECES <const> = 8

--- The most bytes of files that are kept, and the most names. Once there are more, all of them are forgotten.
local MOST_BYTES <const>, MOST_NAMES <const> = 256 << 20, 500000

--- The largest file that is asked for ahead, and the most bytes of such files after one miss.
local SMALL <const>, MOST_AHEAD <const> = 256 << 10, 2 << 20

--- The most names in a folder for which each is looked at ahead, and the most folders that one miss asks for.
local MOST_LOOKS <const>, MOST_FOLDERS <const> = 2000, 1000

--- How many names count as one folder more.
local NAMES_A_FOLDER <const> = 32

--- Misses that are less than this apart belong to one walk of a program.
local SOON <const> = Clock.seconds(2)

--- After so long without a word of the server, it is asked if it is there. A connection can end with no sign of it, as
--- a computer goes to sleep, and then no change is told.
local QUIET <const> = Clock.seconds(10)

--- Its number on each system.
local EIO <const> = 5

local READS <const>: FileTree.How = { reads = true, writes = false, appends = false, empties = false }

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- What is known of a path.
local class Node
  mut look?: FileTree.Look
  mut names?: {string: FileTree.Kind}
  --- How many those are.
  mut named: integer
  mut data?: string
  --- The pieces of a long file, the first one at 0, and how many bytes they have.
  mut pieces: mut {integer: string}
  mut in_pieces: integer
  mut children: mut {string: Node}
  --- How many times something of it was forgotten.
  mut turn: integer
  --- Whether it is a folder of which nothing is kept, as no disk has it.
  mut passes: boolean
  --- Whether a program asked for something in the folder that was not here. All of it is asked for at the next such time.
  mut wanted: boolean
  --- Whether all that is in the folder was looked at, or is now.
  mut filled: boolean
  --- Whether all folders below were asked for.
  mut walked: boolean
  --- The tasks that ask for what is in the folder, and for the bytes.
  mut filling?: Poll.Task
  mut reading?: Poll.Task
end

local function new_node(): Node
  return {
    look = nil, names = nil, named = 0, data = nil, pieces = {}, in_pieces = 0, children = {}, turn = 0, passes = false, wanted = false, filled = false, walked = false, filling = nil, reading = nil,
  }
end

--- How many folders, or how many bytes, can still be asked for.
local record Budget
  mut left: integer
end

local function joined(folder: string, name: string): string
  return (if folder == "/" then "" else folder end) .. "/" .. name
end

--- Returns the last folder that leads to both `one` and `other`.
local function above_both(one: string, other: string): string
  local at = one
  while at ~= "/" and at ~= other and other:sub(1, #at + 1) ~= at .. "/" do
    at = FileTree.parent_of(at)
  end
  return at
end

local function same(one: FileTree.Look, other: FileTree.Look): boolean
  return one.id == other.id and one.size == other.size and one.modified == other.modified and one.changed == other.changed and
    one.mode == other.mode and one.kind == other.kind
end

--- A file or folder that is open to be read, of which all that was read is here. It asks the server for the rest, and for all once
--- it may have changed.
local class Kept is FileTree.Lockable
  is_dir: boolean
  cache: Cache
  path: string
  node: Node
  --- The turn of `node` at the open. Another one says that the file may have changed.
  turn: integer
  number: integer
  its: FileTree.Look
  --- All bytes; nil for a file that is kept in pieces.
  data?: string
  mut locks?: FileTree.Lockable
  --- The same file as the server has it open, once that was needed.
  mut live?: FileTree.Open
  --- What opens it there, for a file that is kept in pieces: one that is missing can then still be read once the file has no name.
  mut opening?: Poll.Task
  --- Whether a program has bytes of it from this open.
  mut given: boolean
  --- Whether it may have changed since, so that `live` answers.
  mut moved: boolean
  --- The piece that a program reads next if it reads on, and how many it then gets.
  mut next_piece: integer
  mut stride: integer
  --- Whether another file has its name since, or none. What was read then stays what it has.
  mut nameless: boolean

  --- Opens what is at `path` at the server, if it is this file. Returns if it is.
  function opens_at(self, path: string): (boolean) | (nil, string, integer)
    local open, why, errno = self.cache.far:open(path, READS)
    if open == nil then
      if errno ~= sys.ENOENT and errno ~= sys.ENOTDIR and errno ~= sys.ELOOP then
        return nil, why, errno
      end
      return false
    end
    local look, look_why, look_errno = open:look()
    -- It can be closed here meanwhile.
    if look ~= nil and look.id == self.its.id and self.live == nil and self.cache.kept[self] ~= nil then
      self.live = open
      return true
    end
    if look ~= nil and look.kind == "file" and self.opening ~= nil and not self.given and self.live == nil and self.cache.kept[self] ~= nil then
      -- Another file has the name since the open here, and no program has bytes of the one before. This is as if the open came now.
      self.live, self.moved = open, true
      return true
    end
    local _, _, _ = open:close(true)
    if look == nil then return nil, look_why, look_errno end
    return self.live ~= nil
  end

  --- Opens the file at the server if nothing did.
  function opens(self): (true) | (false, string, integer)
    local opening = self.opening
    if opening ~= nil and ninep_client.parks() then
      local _, _ = opening:join()
    end
    return self:opens_now()
  end

  --- Opens the file at the server, under the name that it has now.
  function opens_now(self): (true) | (false, string, integer)
    if self.live ~= nil or self.nameless then return true end
    local found, why, errno = self:opens_at(self.path)
    if found == nil then return false, why, errno end
    if found then return true end
    local id = self.its.id
    if id ~= nil then
      local marks, marks_why, marks_errno = self.cache.far:marks({ [id] = true })
      if marks == nil and marks_errno ~= sys.EOPNOTSUPP then
        return false, marks_why, marks_errno
      end
      local mark = if marks ~= nil then marks[id] else nil end
      if mark ~= nil and mark.name ~= "" then
        found, why, errno = self:opens_at(mark.name)
        if found == nil then return false, why, errno end
      end
    end
    if self.live == nil then self.nameless = true end
    return true
  end

  --- Opens the file at the server if it may have changed. `asks` is whether to ask one that does not tell of changes.
  function settle(self, asks: boolean): (true) | (false, string, integer)
    if self.moved or self.nameless then return true end
    if self.cache.hearing and ninep_client.parks() then self.cache:ready() end
    if self.cache.hearing then
      if self.node.turn == self.turn then return true end
    elseif self.cache.deaf and not asks then
      return true
    elseif self.cache.deaf then
      local look, _, _ = self.cache.far:look(self.path)
      if look ~= nil and same(look, self.its) then return true end
    end
    local opened, why, errno = self:opens()
    if not opened then return false, why, errno end
    self.moved = true
    return true
  end

  function look(self): (FileTree.Look) | (nil, string, integer)
    local settled, why, errno = self:settle(true)
    if not settled then return nil, why, errno end
    if self.moved and self.live ~= nil then return self.live!:look() end
    return if self.nameless then { ...self.its, nameless = true } else self.its end
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    if self.is_dir then return nil, refused(sys.EISDIR) end
    local size = if self.data ~= nil then #self.data! else self.its.size end
    local settled, why, errno = self:settle(at >= size)
    if not settled then return nil, why, errno end
    if self.moved and self.live ~= nil then return self.live!:read(at, count) end
    local data = self.data
    if at >= size then return "" end
    if data == nil then return self:read_pieces(at, math.min(count, size - at)) end
    return if at == 0 and count >= size then data else data:sub(at + 1, at + math.min(count, size - at)) end
  end

  --- Returns `count` bytes at `at`, all of which are before the end, and keeps each piece that they are in.
  function read_pieces(self, at: integer, count: integer): (string) | (nil, string, integer)
    local parts: mut {string} = {}
    local first, last = at // PIECE, (at + count - 1) // PIECE
    local number = first
    while number <= last do
      local piece = if self.node.turn == self.turn then self.node.pieces[number] else nil end
      if piece == nil then
        local found, why, errno = self:ask_pieces(number, last)
        if found == nil then return nil, why, errno end
        piece = found
      end
      self.given = true
      local from, to = math.max(at - number * PIECE, 0), at + count - number * PIECE
      parts[#parts + 1] = if from == 0 and to >= #piece then piece else piece:sub(from + 1, to) end
      -- The file was made shorter meanwhile.
      if #piece < math.min(PIECE, self.its.size - number * PIECE) then break end
      number = number + 1
    end
    return if #parts == 1 then parts[1]! else table.concat(parts) end
  end

  --- Asks for the piece `number` and those after it that are not here, up to `last` at least if they fit in one answer. Returns
  --- the first of them.
  function ask_pieces(self, number: integer, last: integer): (string) | (nil, string, integer)
    local node = self.node
    self.stride = if number == self.next_piece then math.min(self.stride * 2, MOST_PIECES) else 1 end
    local most = math.min(math.max(self.stride, last - number + 1), MOST_PIECES, (self.its.size - 1) // PIECE - number + 1)
    local many = 1
    while many < most and node.pieces[number + many] == nil do
      many = many + 1
    end
    self.next_piece = number + many
    local opened, why, errno = self:opens()
    if not opened then return nil, why, errno end
    local live = self.live
    if live == nil then return nil, refused(EIO) end
    local parts: mut {string} = {}
    local got, wants = 0, many * PIECE
    while got < wants do
      local data, read_why, read_errno = live:read(number * PIECE + got, wants - got)
      if data == nil then return nil, read_why, read_errno end
      if data == "" then break end
      parts[#parts + 1], got = data, got + #data
    end
    local data = table.concat(parts)
    self.cache:keep_pieces(node, self.turn, number, data, self.its.size)
    return data:sub(1, PIECE)
  end

  function write(self, _: integer, _: string): (true) | (false, string, integer)
    return false, refused(sys.EBADF)
  end

  function resize(self, _: integer): (true) | (false, string, integer)
    return false, refused(sys.EINVAL)
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    self.cache.kept[self] = nil
    local live = self.live
    if live == nil then return true end
    return live:close(keeps)
  end

  function set(self, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local opened, why, errno = self:opens()
    if not opened then return false, why, errno end
    local live = self.live
    if live == nil then return false, refused(sys.ENOENT) end
    if live.set == nil then return false, refused(sys.EPERM) end
    local _ <close> = self.cache:forgetting("file", self.path)
    return live:set(mode, modified)
  end

  function where(self): (string) | (nil, string, integer)
    local settled, why, errno = self:settle(true)
    if not settled then return nil, why, errno end
    local live = self.live
    if live ~= nil and live.where ~= nil then return live:where() end
    if self.nameless then return nil, refused(sys.ENOENT) end
    return self.path
  end

  --- Returns the locks of the file. What is read under a lock comes from the server.
  function its_locks(self): (FileTree.Lockable) | (nil, string, integer)
    local opened, why, errno = self:opens()
    if not opened then return nil, why, errno end
    local live = self.live
    if live == nil then return nil, refused(sys.ENOENT) end
    self.moved = true
    local locks = live.locks
    if locks == nil then return nil, refused(sys.EOPNOTSUPP) end
    return locks
  end

  function lock(self, how: string): (boolean) | (nil, string, integer)
    local locks, why, errno = self:its_locks()
    if locks == nil then return nil, why, errno end
    return locks:lock(how)
  end

  function lock_database(self, level: integer): (boolean) | (nil, string, integer)
    local locks, why, errno = self:its_locks()
    if locks == nil then return nil, why, errno end
    return locks:lock_database(level)
  end

  function lock_log(self, part: integer, takes: boolean): (boolean) | (nil, string, integer)
    local locks, why, errno = self:its_locks()
    if locks == nil then return nil, why, errno end
    return locks:lock_log(part, takes)
  end

  function reserved(self): (boolean) | (nil, string, integer)
    local locks, why, errno = self:its_locks()
    if locks == nil then return nil, why, errno end
    return locks:reserved()
  end
end

--- A file that is open to be written. What is known of it is forgotten after each change, so that who wrote reads that.
local class Written is FileTree.Open
  is_dir: boolean
  cache: Cache
  --- The path that this program gave it last.
  mut path: string
  its: FileTree.Open

  function look(self): (FileTree.Look) | (nil, string, integer)
    return self.its:look()
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    return self.its:read(at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    local _ <close> = self.cache:forgetting("file", self.path)
    return self.its:write(at, data)
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    local _ <close> = self.cache:forgetting("file", self.path)
    return self.its:resize(size)
  end

  function sync(self): (true) | (false, string, integer)
    local _ <close> = self.cache:forgetting("file", self.path)
    return self.its:sync()
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    self.cache.written_to[self] = nil
    local _ <close> = self.cache:forgetting("file", self.path)
    return self.its:close(keeps)
  end

  function set(self, mode: integer?, modified: integer?): (true) | (false, string, integer)
    if self.its.set == nil then return false, refused(sys.EPERM) end
    local _ <close> = self.cache:forgetting("file", self.path)
    return self.its:set(mode, modified)
  end

  function where(self): (string) | (nil, string, integer)
    if self.its.where == nil then return self.path end
    return self.its:where()
  end
end

local class Cache is FileTree.Disk
  far: FileTree.Disk
  --- This itself.
  mut disk?: FileTree.Disk
  mut root: Node
  --- How many bytes and names are kept.
  mut bytes: integer
  mut count: integer
  --- What the programs that have this are told.
  changes: changes.Count
  --- Whether the server tells of each change now, and whether it is one that never does.
  mut hearing: boolean
  mut deaf: boolean
  --- The task that hears of them, and where others wait until it does.
  mut listening?: Poll.Task
  started: Poll.Notifier
  --- When the server said something last.
  mut heard_at: integer
  checking: Poll.Flight
  --- The last folder that was missed, whether its names were, when, and how many folders the next miss asks for.
  mut missed?: string
  mut missed_list: boolean
  mut missed_at: integer
  mut folders: integer
  --- The last file of which the bytes were missed, when, and how many bytes the next such miss asks for.
  mut read_last?: string
  mut read_at: integer
  mut ahead: integer
  tasks: mut {Poll.Task: boolean}
  --- The files that are open from here.
  kept: mut {Kept: boolean}
  --- The files that are open from here to be written.
  written_to: mut {Written: boolean}
  mut closed: boolean

  --- Runs `does` in a task that ends with this.
  function begin(self, does: function()): Poll.Task
    local task: Poll.Task? = nil
    local made = Poll.spawn(function()
      does()
      local its = task
      if its ~= nil then self.tasks[its] = nil end
    end)
    task = made
    self.tasks[made] = true
    return made
  end

  function close(self)
    self.closed = true
    for task in pairs(self.tasks) do
      task:cancel()
    end
    self:lose()
  end

  --- Returns what is known of `path`. A path that was not asked for before gets a node.
  function node(self, path: string): Node
    local at = self.root
    for name in path:gmatch("[^/]+") do
      local next_node = at.children[name]
      if next_node == nil then
        next_node = new_node()
        at.children[name] = next_node
        self.count = self.count + 1
      end
      at = next_node
    end
    return at
  end

  --- As `node`, but nil for a path that has none.
  function known(self, path: string): Node?
    local at = self.root
    for name in path:gmatch("[^/]+") do
      local next_node = at.children[name]
      if next_node == nil then return nil end
      at = next_node
    end
    return at
  end

  --- Forgets what `node` is and holds, but not what is below it.
  function clear(self, node: Node)
    node.turn = node.turn + 1
    node.look = nil
    if node.data ~= nil then
      self.bytes = self.bytes - #node.data!
      node.data = nil
    end
    if node.in_pieces > 0 then
      self.bytes = self.bytes - node.in_pieces
      node.pieces, node.in_pieces = {}, 0
    end
  end

  --- Forgets the names in the folder `node`.
  function clear_names(self, node: Node)
    self:clear(node)
    self.count = self.count - node.named
    node.names, node.named, node.wanted, node.filled, node.walked = nil, 0, false, false, false
  end

  --- Forgets `node` and all below it.
  function wipe(self, node: Node)
    self:clear_names(node)
    node.passes = false
    for _, child in pairs(node.children) do
      self:wipe(child)
      self.count = self.count - 1
    end
    node.children = {}
  end

  function forget(self, change: FileTree.Change)
    local path = change.path
    local node = self:known(path)
    if change.what == "name" and path ~= "/" then
      local parent = self:known(FileTree.parent_of(path))
      if parent == nil then return end
      self:clear_names(parent)
      if node ~= nil then
        self:wipe(node)
        parent.children[FileTree.name_of(path)] = nil
        self.count = self.count - 1
      end
    elseif node == nil then
      return
    elseif change.what == "name" then
      self:wipe(node)
    elseif change.what == "folder" then
      self:clear_names(node)
      for _, child in pairs(node.children) do
        self:clear(child)
      end
    else
      self:clear(node)
    end
  end

  --- Takes a notice of the server.
  function told(self, what: {FileTree.Change}?)
    self.heard_at = Clock.monotonic_ns()
    if what == nil then
      self:wipe(self.root)
    else
      for _, change in ipairs(what) do
        self:forget(change)
      end
    end
    self.changes:add(what)
    if not self.hearing then
      self.hearing = true
      self.started:notify_all()
    end
  end

  --- Forgets all, as nobody tells of changes any more.
  function lose(self)
    self.hearing = false
    self:wipe(self.root)
    self.changes:add()
    self.started:notify_all()
  end

  --- Has the server tell of its changes, if it can, and finds if it still does.
  function ready(self)
    if self.count > MOST_NAMES then self:wipe(self.root) end
    if self.hearing then
      if Clock.monotonic_ns() - self.heard_at <= QUIET then return end
      if self.checking:under_way() then
        local _, _ = self.checking:wait_out()
        return
      end
      local _ <close> = self.checking:begin()
      local there, _, errno = self.far:look("/")
      if there == nil and (errno == sys.ECONNREFUSED or errno == sys.ECONNRESET) then
        -- The question went on a new connection if there is one. The task that hears is at the old one.
        if self.listening ~= nil then self.listening!:cancel() end
        self.listening = nil
        self:lose()
      elseif there ~= nil or errno ~= sys.EINTR then
        -- A refusal is a word of the server too.
        self.heard_at = Clock.monotonic_ns()
      end
      return
    end
    if self.deaf or self.closed then return end
    if self.listening == nil then
      local its: Poll.Task? = nil
      its = self:begin(function()
        local heard = false
        local errno = self:hear_far(function(what: {FileTree.Change}?)
          heard = true
          self:told(what)
        end)
        -- One that never began is not asked again: an older server ends the connection at the question.
        if not heard and errno ~= sys.ECONNREFUSED and errno ~= sys.EINTR and errno ~= 0 then
          self.deaf = true
        end
        if self.listening == its then
          self.listening = nil
          self:lose()
        end
      end)
      self.listening = its
    end
    while self.listening ~= nil and not self.hearing do
      if self.started:wait() == nil then return end
    end
  end

  function hear_far(self, told: function(what: {FileTree.Change}?)): integer
    return if self.far.hear ~= nil then self.far:hear(told) else sys.EOPNOTSUPP end
  end

  function fetch_far(self, path: string): (FileTree.Fetched) | (nil, string, integer)
    if self.far.fetch == nil then return nil, refused(sys.EOPNOTSUPP) end
    return self.far:fetch(path, LARGEST)
  end

  --- Keeps `look`, and `data` if given, which were asked for in the turn `turn` of `node`. Returns the turn that they are of.
  function keep(self, node: Node, turn: integer, look: FileTree.Look, data?: string): integer
    self.heard_at = Clock.monotonic_ns()
    if look.on_disk ~= true or (look.untold == true and not self.deaf) then
      if look.kind == "dir" then node.passes = true end
      return turn
    end
    if node.turn ~= turn or not (self.hearing or self.deaf) then return turn end
    if self.deaf and node.look ~= nil and not same(look, node.look!) then self:clear(node) end
    if self.bytes + #(data or "") > MOST_BYTES then
      self:wipe(self.root)
      return turn
    end
    node.look, node.passes = look, false
    -- The size of a file that the system computes, such as one in /proc, is another one than that of its bytes, and it changes with no
    -- sign.
    if data ~= nil and #data == look.size then
      self.bytes = self.bytes + #data - #(node.data or "")
      node.data = data
    end
    return node.turn
  end

  --- Keeps `data`, the pieces from `number` on of a file with `size` bytes, which were asked for in the turn `turn` of `node`.
  function keep_pieces(self, node: Node, turn: integer, number: integer, data: string, size: integer)
    self.heard_at = Clock.monotonic_ns()
    if node.turn ~= turn or not (self.hearing or self.deaf) then return end
    if self.bytes + #data > MOST_BYTES then
      self:wipe(self.root)
      return
    end
    for from = 0, #data - 1, PIECE do
      local piece = data:sub(from + 1, from + PIECE)
      local at = number + from // PIECE
      if node.pieces[at] == nil and #piece == math.min(PIECE, size - at * PIECE) then
        node.pieces[at] = piece
        node.in_pieces = node.in_pieces + #piece
        self.bytes = self.bytes + #piece
      end
    end
  end

  --- Returns if `path` is not there, as the names of a folder on the way say, and then if the folder that it would be in is.
  function absent(self, path: string): (boolean, boolean)
    local at = self.root
    for name, slash in path:gmatch("([^/]+)(/?)") do
      local names = at.names
      if names ~= nil and names[name] == nil then return true, slash == "" end
      local next_node = at.children[name]
      if next_node == nil then return false, false end
      at = next_node
    end
    return false, false
  end

  function look_far(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    local node = self:node(path)
    local turn = node.turn
    local look, why, errno, in_dir = self.far:look(path)
    if look == nil then return nil, why, errno, in_dir end
    local _ = self:keep(node, turn, look)
    return look
  end

  function list_far(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    local node = self:node(path)
    if node.passes then return self.far:list(path) end
    local turn = node.turn
    -- Only a look says if a disk has it.
    local looks: Poll.Task? = nil
    if node.look == nil then
      looks = self:begin(function() local _, _, _ = self:look_far(path) end)
    end
    local names, why, errno = self.far:list(path)
    if looks ~= nil then local _, _ = looks:join() end
    if names == nil then return nil, why, errno end
    if self.hearing and node.turn == turn and node.look ~= nil then
      local many = 0
      for _ in pairs(names) do
        many = many + 1
      end
      self.count = self.count - node.named + many
      node.names, node.named = names, many
    end
    return names
  end

  --- Asks for what each name in the folder `path` is, in a task.
  function fill(self, path: string)
    local node = self:node(path)
    if node.filled or node.passes then return end
    node.filled = true
    local its: Poll.Task? = nil
    its = self:begin(function()
      -- Another can have begun since.
      local _ <close> = Defer.new(function()
        if node.filling == its then node.filling = nil end
      end)
      if node.names == nil then local _, _, _ = self:list_far(path) end
      local tasks: mut {Poll.Task} = {}
      if node.names ~= nil and node.named <= MOST_LOOKS then
        for name in pairs(node.names!) do
          local below = joined(path, name)
          if self:node(below).look == nil then
            tasks[#tasks + 1] = self:begin(function() local _, _, _ = self:look_far(below) end)
          end
        end
      end
      for _, task in ipairs(tasks) do
        local _, _ = task:join()
      end
    end)
    node.filling = its
  end

  --- Asks for the folder `path` and those below it, for as many as `budget` has.
  function walk(self, path: string, budget: Budget)
    local node = self:node(path)
    if node.walked or node.passes then return end
    if budget.left <= 0 and not node.filled then return end
    if node.names == nil then
      budget.left = budget.left - 1
      local _, _, _ = self:list_far(path)
    end
    local names = node.names
    if names == nil then return end
    -- Each name is a question too.
    if not node.filled then budget.left = budget.left - node.named // NAMES_A_FOLDER end
    self:fill(path)
    local folders: mut {string} = {}
    for name, kind in pairs(names) do
      if kind == "dir" then folders[#folders + 1] = name end
    end
    table.sort(folders)
    local tasks: mut {Poll.Task} = {}
    for _, name in ipairs(folders) do
      tasks[#tasks + 1] = self:begin(function() self:walk(joined(path, name), budget) end)
    end
    for _, task in ipairs(tasks) do
      local _, _ = task:join()
    end
    if budget.left > 0 and node.names == names then node.walked = true end
  end

  --- Asks ahead, as a program asked for something in the folder `path` that is not here. `listed` is whether it asked for the names.
  function miss(self, path: string, listed: boolean)
    local node = self:node(path)
    if node.passes then return end
    -- One look can be on the way to a file below. A large folder that changes all the time would then be asked for again and again.
    if listed or node.wanted then self:fill(path) end
    node.wanted = true
    local now = Clock.monotonic_ns()
    local last, last_listed = self.missed, self.missed_list
    if now - self.missed_at > SOON then last = nil end
    self.missed, self.missed_list, self.missed_at = path, listed, now
    if last == nil then
      self.folders = 16
      return
    end
    local top = above_both(path, last)
    -- Who looks at a folder and then in it, or back in the one above, is on the way to a file, and walks through nothing. Only who
    -- lists both does.
    if (top == last or top == path) and not (listed and last_listed) then return end
    local budget: Budget = { left = self.folders }
    self.folders = math.min(self.folders * 2, MOST_FOLDERS)
    local _ = self:begin(function()
      local at = path
      self:walk(at, budget)
      while at ~= top and budget.left > 0 do
        at = FileTree.parent_of(at)
        self:walk(at, budget)
      end
    end)
  end

  --- Waits until the folder of `path` is filled, if a task does that.
  function wait_for(self, path: string)
    local parent = self:known(FileTree.parent_of(path))
    local filling = if parent ~= nil then parent.filling else nil end
    if filling ~= nil then local _, _ = filling:join() end
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    if not ninep_client.parks() then return self.far:look(path) end
    self:ready()
    if not self.hearing then return self.far:look(path) end
    local look = self:node(path).look
    if look ~= nil then return look end
    self:wait_for(path)
    look = self:node(path).look
    if look ~= nil then return look end
    local lacks, in_dir = self:absent(path)
    if lacks then
      local why, errno = refused(sys.ENOENT)
      return nil, why, errno, in_dir
    end
    local folder = FileTree.parent_of(path)
    if path ~= "/" and not self:node(folder).filled then self:miss(folder, false) end
    return self:look_far(path)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    if not ninep_client.parks() then return self.far:list(path) end
    self:ready()
    if not self.hearing then return self.far:list(path) end
    local node = self:node(path)
    if node.names == nil and node.filling ~= nil then
      local _, _ = node.filling!:join()
      node = self:node(path)
    end
    if node.names ~= nil then return node.names! end
    local names, why, errno = self:list_far(path)
    if names == nil then return nil, why, errno end
    self:miss(path, true)
    return names
  end

  --- Asks for the bytes of `path` in a task, if none does.
  function read_ahead(self, path: string, node: Node)
    local turn = node.turn
    node.reading = self:begin(function()
      local _ <close> = Defer.new(function() node.reading = nil end)
      local fetched, _, _ = self:fetch_far(path)
      if fetched ~= nil then
        local _ = self:keep(node, turn, fetched.look, fetched.data)
        if fetched.open ~= nil then local _, _ = fetched.open!:close(true) end
      end
    end)
  end

  --- Asks for the small files in the folder `path` and below it whose names come after `after`, in the order of a walk, for as
  --- many bytes as `budget` has. It asks for no names.
  function read_below(self, path: string, after: string, budget: Budget)
    local node = self:known(path)
    if node == nil or node.names == nil or node.passes then return end
    local names: mut {string} = {}
    for name in pairs(node.names!) do
      if name > after then names[#names + 1] = name end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local child = node.children[name]
      local look = if child ~= nil then child.look else nil end
      if child == nil or look == nil then
        continue
      elseif look.kind == "dir" then
        self:read_below(joined(path, name), "", budget)
      elseif look.kind == "file" and child.data == nil and child.reading == nil and look.size <= SMALL then
        budget.left = budget.left - look.size
        if budget.left >= 0 then self:read_ahead(joined(path, name), child) end
      end
      if budget.left <= 0 then return end
    end
  end

  --- Asks for small files that a walk comes to after `path`, as a program asked for its bytes, which are not here.
  function read_beside(self, path: string)
    local now = Clock.monotonic_ns()
    local last = self.read_last
    if now - self.read_at > SOON then last = nil end
    self.read_last, self.read_at = path, now
    if last == nil then
      self.ahead = MOST_AHEAD // 4
      return
    end
    local budget: Budget = { left = self.ahead }
    self.ahead = math.min(self.ahead * 2, MOST_AHEAD)
    local folder = FileTree.parent_of(path)
    local top = above_both(folder, FileTree.parent_of(last))
    local at, name = folder, FileTree.name_of(path)
    while true do
      self:read_below(at, name, budget)
      if at == top or budget.left <= 0 then break end
      at, name = FileTree.parent_of(at), FileTree.name_of(at)
    end
    if budget.left > 0 then self:read_below(folder, "", budget) end
  end

  --- Returns what was found of `path` in the turn `turn`, open. `live` is the same file as the server has it open, if it has.
  function opened(self, path: string, node: Node, turn: integer, look: FileTree.Look, data: string?, live: FileTree.Open?): FileTree.Open
    local open: Kept = {
      is_dir = look.kind == "dir", asked = nil, cache = self, path = path, node = node, turn = turn, number = look.id or 0, its = look,
      data = data, locks = nil, live = live, opening = nil, given = false, moved = false, nameless = false, next_piece = 0, stride = 1,
    }
    open.locks = open
    self.kept[open] = true
    if data == nil and live == nil and look.size > LARGEST and look.kind == "file" then
      open.opening = self:begin(function() local _, _, _ = open:opens_now() end)
    end
    return open
  end

  --- Opens `path` to be read, with all of its bytes if they are to be kept.
  function read(self, path: string): (FileTree.Open) | (nil, string, integer)
    self:ready()
    local node = self:node(path)
    if self.hearing then
      if node.reading ~= nil then
        local _, _ = node.reading!:join()
        node = self:node(path)
      end
      local look = node.look
      if look ~= nil and look.kind == "link" then return nil, refused(sys.ELOOP) end
      if look ~= nil and (look.kind == "dir" or node.data ~= nil or look.size > LARGEST) then
        return self:opened(path, node, node.turn, look, node.data, nil)
      end
      if look == nil then
        self:wait_for(path)
        if self:absent(path) then return nil, refused(sys.ENOENT) end
        local folder = FileTree.parent_of(path)
        if path ~= "/" and not self:node(folder).filled then self:miss(folder, false) end
        node = self:node(path)
      end
      if not self:node(FileTree.parent_of(path)).passes then self:read_beside(path) end
    elseif node.data ~= nil or (node.look ~= nil and node.look!.size > LARGEST) then
      local look, why, errno = self.far:look(path)
      if look == nil then return nil, why, errno end
      node = self:node(path)
      if node.look ~= nil and same(look, node.look!) and (node.data ~= nil or look.size > LARGEST) then
        return self:opened(path, node, node.turn, look, node.data, nil)
      end
      self:clear(node)
    end
    local turn = node.turn
    local fetched, why, errno = self:fetch_far(path)
    if fetched == nil then return nil, why, errno end
    local look = fetched.look
    if look.on_disk ~= true and fetched.open ~= nil then
      local _ = self:keep(node, turn, look)
      return fetched.open!
    end
    if fetched.data ~= nil and (#fetched.data! ~= look.size or (look.untold == true and not self.deaf)) then
      -- The system computes it, it changes just now, or nothing would tell of a change.
      return self.far:open(path, READS)
    end
    turn = self:keep(node, turn, look, fetched.data)
    return self:opened(path, node, turn, look, fetched.data, fetched.open)
  end

  --- Returns `open`, the file at `path` that is open to be written, as one that this hears of.
  function written(self, path: string, open: FileTree.Open?, why: string?, errno: integer?): (FileTree.Open) | (nil, string, integer)
    if open == nil then return nil, why or "", errno or 0 end
    local made: Written = { is_dir = open.is_dir, asked = nil, cache = self, path = path, its = open, locks = open.locks }
    self.written_to[made] = true
    return made
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    if how.writes then
      local open, why, errno = self.far:open(path, how)
      self:forget({ path = path, what = "file" })
      return self:written(path, open, why, errno)
    end
    if not ninep_client.parks() then return self.far:open(path, how) end
    return self:read(path)
  end

  --- Returns what forgets `paths` once it is closed: after the server changed them, or refused to.
  function forgetting(self, what: FileTree.Extent, ...: string): Defer
    local paths = { ... }
    return Defer.new(function()
      for _, path in ipairs(paths) do
        self:forget({ path = path, what = what })
      end
    end)
  end

  function create(self, path: string, how: FileTree.How, mode: integer, new: boolean): (FileTree.Open) | (nil, string, integer)
    local open, why, errno = self.far:create(path, how, mode, new)
    local parent = self:known(FileTree.parent_of(path))
    local names = if parent ~= nil then parent.names else nil end
    local there = names ~= nil and names[FileTree.name_of(path)] == "file"
    self:forget({ path = path, what = if there then "file" else "name" end })
    return self:written(path, open, why, errno)
  end

  --- Opens what is open from here at `path` and below it at the server too, before this program takes the name away. It then
  --- goes on with the same file.
  function hold(self, path: string)
    local those: mut {Kept} = {}
    for open in pairs(self.kept) do
      if open.path == path or open.path:sub(1, #path + 1) == path .. "/" then
        those[#those + 1] = open
      end
    end
    for _, open in ipairs(those) do
      if self.kept[open] ~= nil then local _, _, _ = open:opens() end
    end
  end

  --- Has the files that are open to be written below `from` forget what is known of their new paths.
  function moved(self, from: string, to: string)
    for open in pairs(self.written_to) do
      if open.path == from or open.path:sub(1, #from + 1) == from .. "/" then
        open.path = to .. open.path:sub(#from + 1)
      end
    end
  end

  function make_directory(self, path: string, mode: integer): (true) | (false, string, integer)
    local _ <close> = self:forgetting("name", path)
    return self.far:make_directory(path, mode)
  end

  function make(self, path: string): (true) | (false, string, integer)
    local _ <close> = self:forgetting("name", path)
    return self.far:make(path)
  end

  function link(self, path: string, target: string): (true) | (false, string, integer)
    local _ <close> = self:forgetting("name", path)
    return self.far:link(path, target)
  end

  function take_away(self, path: string, what: FileTree.Removal): (true) | (false, string, integer)
    self:hold(path)
    local _ <close> = self:forgetting("name", path)
    return self.far:take_away(path, what)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    self:hold(path)
    local _ <close> = self:forgetting("name", path)
    return self.far:remove(path)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    self:hold(from)
    self:hold(to)
    local _ <close> = self:forgetting("name", from, to)
    local done, why, errno = self.far:rename(from, to)
    if not done then return false, why, errno end
    self:moved(from, to)
    return true
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    self:hold(from)
    self:hold(to)
    local _ <close> = self:forgetting("name", from, to)
    local done, why, errno = self.far:rename_new(from, to)
    if not done then return false, why, errno end
    self:moved(from, to)
    return true
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    self:hold(path)
    local _ <close> = self:forgetting("name", path)
    return self.far:store(path, mode, data, kept)
  end

  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local _ <close> = self:forgetting("file", path)
    return self.far:set(path, mode, modified)
  end

  function marks(self, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    return self.far:marks(ids)
  end

  --- As [`FileTree.Disk.counted`] has it.
  function counted(self, seen: integer): (integer, {FileTree.Change}?) | (nil, integer)
    self:ready()
    if not self.hearing then return nil, if self.deaf then sys.EOPNOTSUPP else sys.EINTR end end
    local count, changed = self.changes:since(seen)
    if count == nil then return nil, changed end
    return count, changed
  end

  function whole(self, path: string, most: integer): (string) | (nil, string, integer)
    if not ninep_client.parks() then
      if self.far.whole == nil then return nil, refused(sys.EOPNOTSUPP) end
      return self.far:whole(path, most)
    end
    local open, why, errno = self:read(path)
    if open == nil then return nil, why, errno end
    local parts: mut {string} = {}
    local at = 0
    while at < most do
      local data, read_why, read_errno = open:read(at, math.min(most - at, 1 << 20))
      if data == nil then
        local _, _ = open:close(true)
        return nil, read_why, read_errno
      end
      if data == "" then break end
      parts[#parts + 1], at = data, at + #data
    end
    local _, _ = open:close(true)
    return if #parts == 1 then parts[1]! else table.concat(parts) end
  end

  function listen(self): (FileTree.News) | (nil, string, integer)
    if self.far.listen == nil then return nil, refused(sys.EOPNOTSUPP) end
    return self.far:listen()
  end
end

local record cache_tree
  type Cache = Cache
end

--- Returns a cache of `far`, a disk as [`ninep_client.disk`] gives it, in a task of [`Poll.run`]. Nothing is asked before the first
--- call. Close it once nobody has it.
function cache_tree.new(far: FileTree.Disk): Cache
  local made: Cache = {
    far = far, disk = nil, root = new_node(), bytes = 0, count = 0, changes = changes.new(), hearing = false, deaf = false, listening = nil,
    started = Poll.notifier(), heard_at = 0, checking = Poll.flight("the files of this mount cannot be used here while a task asks for them"),
    missed = nil, missed_list = false, missed_at = 0, folders = 0, read_last = nil, read_at = 0, ahead = 0, tasks = {}, kept = {}, written_to = {}, closed = false, path_of = nil, hear = nil, fetch = nil,
  }
  made.disk = made
  return made
end

return cache_tree
