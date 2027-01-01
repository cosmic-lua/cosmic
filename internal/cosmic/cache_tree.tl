--- Internal: a cache in front of a disk that another program serves ([`Directory.mount`] with `cache`), for a connection that is
--- slow. It is a disk too, so the programs that the mounting program starts share it.
---
--- Only what [`FileTree.Look.on_disk`] is true for is kept, in memory. All other files, such as those of events, are asked for as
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

--- The largest file that is kept. Who reads a longer one should not wait until it is here as a whole.
local LARGEST <const> = 4 << 20

--- The most bytes of files that are kept, and the most names. Once there are more, all of them are forgotten.
local MOST_BYTES <const>, MOST_NAMES <const> = 256 << 20, 500000

--- The largest file that is asked for ahead, and the most bytes of such files after one miss.
local SMALL <const>, MOST_AHEAD <const> = 64 << 10, 1 << 20

--- The most names in a folder for which each is looked at ahead, and the most folders that one miss asks for.
local MOST_LOOKS <const>, MOST_FOLDERS <const> = 2000, 1000

--- Misses that are less than this apart belong to one walk of a program.
local SOON <const> = Clock.seconds(2)

--- After so long without a word of the server, it is asked if it is there. A connection can end with no sign of it, as
--- a computer goes to sleep, and then no change is told.
local QUIET <const> = Clock.seconds(10)

local READS <const>: FileTree.How = { reads = true, writes = false, appends = false, empties = false }

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- What is known of a path.
local class Node
  mut look?: FileTree.Look
  mut names?: {string: FileTree.Kind}
  mut data?: string
  mut children: mut {string: Node}
  --- How many times something of it was forgotten.
  mut turn: integer
  --- Whether it is a folder of which nothing is kept, as no disk has it.
  mut passes: boolean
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
    look = nil, names = nil, data = nil, children = {}, turn = 0, passes = false, filled = false, walked = false, filling = nil, reading = nil,
  }
end

--- How many folders a walk can still ask for.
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

--- A file or folder that is open to be read, of which all is here. It asks the server only once it may have changed.
local class Kept is FileTree.Lockable
  is_dir: boolean
  cache: Cache
  path: string
  node: Node
  number: integer
  its: FileTree.Look
  data: string
  mut locks?: FileTree.Lockable
  --- The same file as the server has it open, from its first change on.
  mut live?: FileTree.Open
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
    if look ~= nil and look.id == self.its.id and self.live == nil then
      self.live = open
      return true
    end
    local _, _, _ = open:close(true)
    if look == nil then return nil, look_why, look_errno end
    return self.live ~= nil
  end

  --- Opens the file at the server, under the name that it has now.
  function opens(self): (true) | (false, string, integer)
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
    if self.live ~= nil or self.nameless then return true end
    local node = self.node
    if self.cache.hearing then
      if if self.is_dir then node.look == self.its else node.data == self.data end then
        return true
      end
    elseif self.cache.deaf and not asks then
      return true
    elseif self.cache.deaf then
      local look, _, _ = self.cache.far:look(self.path)
      if look ~= nil and same(look, self.its) then return true end
    end
    return self:opens()
  end

  function look(self): (FileTree.Look) | (nil, string, integer)
    local settled, why, errno = self:settle(true)
    if not settled then return nil, why, errno end
    if self.live ~= nil then return self.live!:look() end
    return if self.nameless then { ...self.its, nameless = true } else self.its end
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    if self.is_dir then return nil, refused(sys.EISDIR) end
    local settled, why, errno = self:settle(at >= #self.data)
    if not settled then return nil, why, errno end
    if self.live ~= nil then return self.live!:read(at, count) end
    local data = self.data
    return if at == 0 and count >= #data then data elseif at >= #data then "" else data:sub(at + 1, at + math.min(count, #data - at)) end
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
  path: string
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
  --- The last folder that was missed, when, and how many folders the next miss asks for.
  mut missed?: string
  mut missed_at: integer
  mut folders: integer
  --- When the bytes of a file were missed last, and how many bytes the next such miss asks for.
  mut read_at: integer
  mut ahead: integer
  tasks: mut {Poll.Task: boolean}
  --- The files that are open from here.
  kept: mut {Kept: boolean}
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
  end

  --- Forgets the names in the folder `node`.
  function clear_names(self, node: Node)
    self:clear(node)
    node.names, node.filled, node.walked = nil, false, false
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
    if self.hearing then
      if Clock.monotonic_ns() - self.heard_at <= QUIET then return end
      if self.checking:under_way() then
        local _, _ = self.checking:wait_out()
        return
      end
      local _ <close> = self.checking:begin()
      local there, _, errno = self.far:look("/")
      if there ~= nil then
        self.heard_at = Clock.monotonic_ns()
      elseif errno ~= sys.EINTR then
        self:lose()
      end
      return
    end
    if self.deaf or self.closed then return end
    if self.listening == nil then
      self.listening = self:begin(function()
        local heard = false
        local errno = self:hear_far(function(what: {FileTree.Change}?)
          heard = true
          self:told(what)
        end)
        -- One that never began is not asked again: an older server ends the connection at the question.
        if not heard and errno ~= sys.ECONNREFUSED and errno ~= sys.EINTR and errno ~= 0 then
          self.deaf = true
        end
        self.listening = nil
        self:lose()
      end)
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

  --- Keeps `look`, and `data` if given, which were asked for in the turn `turn` of `node`.
  function keep(self, node: Node, turn: integer, look: FileTree.Look, data?: string)
    self.heard_at = Clock.monotonic_ns()
    if look.on_disk ~= true then
      if look.kind == "dir" then node.passes = true end
      return
    end
    if node.turn ~= turn or not (self.hearing or self.deaf) then return end
    if self.count > MOST_NAMES or self.bytes + #(data or "") > MOST_BYTES then
      self:wipe(self.root)
      return
    end
    node.look = look
    if data ~= nil then
      self.bytes = self.bytes + #data - #(node.data or "")
      node.data = data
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
    self:keep(node, turn, look)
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
    if self.hearing and node.turn == turn and node.look ~= nil then node.names = names end
    return names
  end

  --- Asks for what each name in the folder `path` is, in a task.
  function fill(self, path: string)
    local node = self:node(path)
    if node.filled or node.passes then return end
    node.filled = true
    node.filling = self:begin(function()
      local names = node.names
      if names == nil then
        local listed, _, _ = self:list_far(path)
        names = listed
      end
      local many = 0
      for _ in pairs(names or {}) do
        many = many + 1
      end
      local tasks: mut {Poll.Task} = {}
      if node.names ~= nil and many <= MOST_LOOKS then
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
      node.filling = nil
    end)
  end

  --- Asks for the folder `path` and those below it, for as many as `budget` has.
  function walk(self, path: string, budget: Budget)
    local node = self:node(path)
    if node.walked or node.passes then return end
    if node.names == nil then
      if budget.left <= 0 then return end
      budget.left = budget.left - 1
      local _, _, _ = self:list_far(path)
    end
    local names = node.names
    if names == nil then return end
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

  --- Asks ahead, as a program asked for something in the folder `path` that is not here.
  function miss(self, path: string)
    if self:node(path).passes then return end
    self:fill(path)
    local now = Clock.monotonic_ns()
    local last = self.missed
    if now - self.missed_at > SOON then last = nil end
    self.missed, self.missed_at = path, now
    if last == nil then
      self.folders = 16
      return
    end
    local budget: Budget = { left = self.folders }
    self.folders = math.min(self.folders * 2, MOST_FOLDERS)
    local top = above_both(path, last)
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
    if path ~= "/" and not self:node(folder).filled then self:miss(folder) end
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
    self:miss(path)
    return names
  end

  --- Asks for the bytes of `path` in a task, if none does.
  function read_ahead(self, path: string, node: Node)
    node.reading = self:begin(function()
      local turn = node.turn
      local fetched, _, _ = self:fetch_far(path)
      if fetched ~= nil then
        self:keep(node, turn, fetched.look, fetched.data)
        if fetched.open ~= nil then local _, _ = fetched.open!:close(true) end
      end
      node.reading = nil
    end)
  end

  --- Asks for small files beside `path`, as a program asked for its bytes, which are not here. Those after it come first.
  function read_beside(self, path: string)
    local now = Clock.monotonic_ns()
    local most = if now - self.read_at > SOON then 0 else self.ahead end
    self.read_at = now
    self.ahead = math.min(math.max(most * 2, MOST_AHEAD // 4), MOST_AHEAD)
    local folder, its_name = FileTree.parent_of(path), FileTree.name_of(path)
    local parent = self:node(folder)
    local names = parent.names
    if names == nil or most == 0 then return end
    local before, after: mut {string}, mut {string} = {}, {}
    for name, kind in pairs(names) do
      if kind == "file" and name ~= its_name then
        local part = if name > its_name then after else before end
        part[#part + 1] = name
      end
    end
    table.sort(before)
    table.sort(after)
    for _, part in ipairs({ after, before }) do
      for _, name in ipairs(part) do
        local node = parent.children[name]
        local look = if node ~= nil then node.look else nil end
        if node == nil or look == nil or node.data ~= nil or node.reading ~= nil or look.size > SMALL then
          continue
        end
        most = most - look.size
        if most < 0 then return end
        self:read_ahead(joined(folder, name), node)
      end
    end
  end

  --- Returns what is kept of `path`, open.
  function opened(self, path: string, node: Node, look: FileTree.Look, data: string): FileTree.Open
    local open: Kept = {
      is_dir = look.kind == "dir", cache = self, path = path, node = node, number = look.id or 0, its = look, data = data, locks = nil,
      live = nil, nameless = false,
    }
    open.locks = open
    self.kept[open] = true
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
      if look ~= nil and (look.kind == "dir" or node.data ~= nil) then
        return self:opened(path, node, look, node.data or "")
      end
      if look ~= nil and look.size > LARGEST then return self.far:open(path, READS) end
      if look == nil then
        self:wait_for(path)
        if self:absent(path) then return nil, refused(sys.ENOENT) end
        local folder = FileTree.parent_of(path)
        if path ~= "/" and not self:node(folder).filled then self:miss(folder) end
        node = self:node(path)
      end
      if not self:node(FileTree.parent_of(path)).passes then self:read_beside(path) end
    elseif node.data ~= nil then
      local look, why, errno = self.far:look(path)
      if look == nil then return nil, why, errno end
      if node.data ~= nil and node.look ~= nil and same(look, node.look!) then
        return self:opened(path, node, look, node.data!)
      end
      self:clear(node)
    end
    local turn = node.turn
    local fetched, why, errno = self:fetch_far(path)
    if fetched == nil then return nil, why, errno end
    self:keep(node, turn, fetched.look, fetched.data)
    if fetched.open ~= nil then return fetched.open! end
    return self:opened(path, node, fetched.look, fetched.data or "")
  end

  --- Returns `open`, the file at `path` that is open to be written, as one that this hears of.
  function written(self, path: string, open: FileTree.Open?, why: string?, errno: integer?): (FileTree.Open) | (nil, string, integer)
    if open == nil then return nil, why or "", errno or 0 end
    local made: Written = { is_dir = open.is_dir, cache = self, path = path, its = open, locks = open.locks }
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
      local _, _, _ = open:opens()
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
    return self.far:rename(from, to)
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    self:hold(from)
    self:hold(to)
    local _ <close> = self:forgetting("name", from, to)
    return self.far:rename_new(from, to)
  end

  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local _ <close> = self:forgetting("file", path)
    return self.far:set(path, mode, modified)
  end

  function marks(self, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    return self.far:marks(ids)
  end

  --- As [`FileTree.Disk.counted`] has it. nil where the server tells of no change.
  function counted(self, seen: integer): (integer, {FileTree.Change}?) | (nil)
    self:ready()
    if not self.hearing then return nil end
    local count, changed = self.changes:since(seen)
    if count == nil then return nil end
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
    missed = nil, missed_at = 0, folders = 0, read_at = 0, ahead = 0, tasks = {}, kept = {}, closed = false, path_of = nil, hear = nil, fetch = nil,
  }
  made.disk = made
  return made
end

return cache_tree
