--- Internal: tells which of the files that [`./internal/cosmic/name_tree.tl`] gave to another program changed since, so that
--- a cache there ([`./internal/cosmic/cache_tree.tl`]) keeps the others.
---
--- Each folder that was asked for is watched, and each one on the way to it. The system says only which folder changed, so all in a
--- folder that was asked for counts as changed. A folder on the way tells that another one is at a name in it: a folder that a
--- program still has open does not tell of its own end. A file with several names can change by one in another folder, so it is
--- watched itself. On macOS a folder does not tell of the bytes of its files, so each file that was asked for is.

local changes = require("internal.cosmic.changes")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local FileTree = require("internal.cosmic.file_tree")
local Mounts = require("internal.cosmic.mounts")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local watch_also = require("internal.cosmic.watch_also")

--- The most folders and files that are watched at a time. On macOS each has a descriptor, and the program needs some of those itself.
local MOST <const> = 50000

--- Its number on each system.
local ENFILE <const> = 23

--- How often a file that gets another name as it is added is added again.
local TRIES <const> = 10

--- The least time between two fresh starts for want of room.
local BETWEEN <const> = Clock.seconds(60)

--- What is watched for a path.
local record Place
  --- Its numbers in the queue. It has several if it is a union, and none if this program may pass the folder but not read it.
  ids: {integer}
  is_dir: boolean
  --- Which file it is.
  dev: integer
  ino: integer
  --- Whether another program asked for it, and not only for what is below it.
  mut asked: boolean
  --- What is watched in it.
  children: mut {string: boolean}
end

local class Watched
  --- The system's queue of changes; -1 once closed.
  mut fd: integer
  changes: changes.Count
  mut most: integer
  --- The devices whose files change with no sign, such as that of `/proc`.
  computed: {integer: boolean}
  mut places: mut {string: Place}
  --- The paths that each number is watched for.
  mut paths: mut {integer: mut {string: boolean}}
  mut count: integer
  --- How often this began again.
  mut restarts: integer
  --- When this last began again for want of room.
  mut began?: integer
  mut reader?: Poll.Task
  --- What [`Mounts.watchers`] has of this.
  mut told?: function()

  --- Has the queue tell of each change of `path`. Returns its number, or an errno.
  function add(self, path: string): (integer) | (nil, integer)
    for _ = 1, TRIES do
      if self.fd < 0 then return nil, sys.EBADF end
      local id, _, errno = sys.watch_add(self.fd, path, true)
      if id == nil then return nil, errno end
      if sys.WATCH_FILES_APART == 0 or id > 0xffffffff then return id end
      -- The system opens the file and then watches it. Another can take its place between the two.
      local st, _, _ = sys.fstat(id)
      local now, _, _ = sys.lstat(path)
      if st ~= nil and now ~= nil and st.dev == now.dev and st.ino == now.ino then return id end
      local _, _, _ = sys.watch_remove(self.fd, id)
    end
    return nil, sys.ENOENT
  end

  --- Takes `id` out of the queue if no path has it.
  function out(self, id: integer)
    if self.paths[id] ~= nil or self.fd < 0 then return end
    local _, _, _ = sys.watch_remove(self.fd, id)
  end

  --- Watches `path`, which is no link, and each folder on the way there. Returns false if its changes are not all told.
  function covers(self, path: string, asked: boolean): boolean
    local place = self.places[path]
    if place ~= nil then
      if asked and #place.ids == 0 then return false end
      place.asked = place.asked or asked
      return true
    end
    local parent = FileTree.parent_of(path)
    local restarts = self.restarts
    if self.fd < 0 or (path ~= "/" and not self:covers(parent, false)) then return false end
    if self.count >= self.most then
      self:full()
      return false
    end
    -- Before it is watched: if another file takes its place between the two, the folder tells of that, and this is not the one.
    local st, _, _ = sys.lstat(path)
    if st == nil then return false end
    local mounted = Mounts.now
    local ids: mut {integer} = {}
    local _ <close> = Defer.new(function()
      for _, id in ipairs(ids) do
        self:out(id)
      end
    end)
    for _, part in ipairs((if mounted ~= nil then mounted.union(path) else nil end) or { path }) do
      local id, errno = self:add(part)
      if id ~= nil then
        ids[#ids + 1] = id
      elseif errno == sys.ENOSPC or errno == sys.EMFILE or errno == ENFILE or errno == sys.ENOMEM then
        self:full()
        return false
      elseif asked or (errno ~= sys.EACCES and errno ~= sys.EPERM) then
        return false
      end
    end
    -- A call for a file that a program serves waits, and other tasks run.
    if self.places[path] ~= nil then return self:covers(path, asked) end
    local above = self.places[parent]
    if self.fd < 0 or self.restarts ~= restarts or (path ~= "/" and above == nil) then
      return false
    end
    for _, id in ipairs(ids) do
      local paths = self.paths[id] or {}
      paths[path] = true
      self.paths[id] = paths
    end
    self.places[path] = { ids = ids, is_dir = st.kind == "dir", dev = st.dev, ino = st.ino, asked = asked, children = {} }
    self.count = self.count + 1
    if above ~= nil and path ~= "/" then above.children[path] = true end
    return true
  end

  --- Watches `path` and what is below it no more.
  function drop(self, path: string)
    local place = self.places[path]
    if place == nil then return end
    for child in pairs(place.children) do
      self:drop(child)
    end
    self.places[path] = nil
    self.count = self.count - 1
    local above = self.places[FileTree.parent_of(path)]
    if above ~= nil then above.children[path] = nil end
    for _, id in ipairs(place.ids) do
      local paths = self.paths[id]
      if paths == nil then continue end
      paths[path] = nil
      if next(paths) == nil then
        self.paths[id] = nil
        self:out(id)
      end
    end
  end

  --- There is no room to watch more. What is watched can be of no use by now, so this begins again, but not often: who asks for more
  --- files than there is room for would else keep none.
  function full(self)
    local now = Clock.monotonic_ns()
    if self.count == 0 or (self.began ~= nil and now - self.began! < BETWEEN) then return end
    self.began = now
    self:restart()
  end

  --- Watches nothing of what it did, and tells that all can have changed.
  function restart(self)
    for id in pairs(self.paths) do
      local _, _, _ = sys.watch_remove(self.fd, id)
    end
    self.places, self.paths, self.count, self.restarts = {}, {}, 0, self.restarts + 1
    self.changes:add(nil)
  end

  --- Tells of what the queue has.
  function take(self, ids: {integer})
    local all: mut {FileTree.Change} = {}
    local gone: mut {string: boolean} = {}
    local changed: mut {string: boolean} = {}
    for _, id in ipairs(ids) do
      if id == 0 then
        self:restart()
        return
      end
      for path in pairs(self.paths[math.abs(id)] or {}) do
        if id < 0 then gone[path] = true else changed[path] = true end
      end
    end
    for path in pairs(changed) do
      local place = self.places[path]
      if place == nil then continue end
      if place.asked then
        all[#all + 1] = { path = path, what = if place.is_dir then "folder" else "file" end }
      end
      -- What another program serves tells of itself, and a question to it can wait for as long as that program does nothing.
      local mounted = Mounts.now
      local children: mut {string} = {}
      for child in pairs(place.children) do
        if mounted == nil or not mounted.elsewhere(child) then children[#children + 1] = child end
      end
      for _, child in ipairs(children) do
        local its = self.places[child]
        local st, _, _ = sys.lstat(child)
        if its ~= nil and (st == nil or st.dev ~= its.dev or st.ino ~= its.ino) then
          gone[child] = true
        end
      end
    end
    -- What is below it has other paths now, or none.
    for path in pairs(gone) do
      all[#all + 1] = { path = path, what = "name" }
      self:drop(path)
    end
    if #all > 0 then self.changes:add(all) end
  end

  --- Reads the queue until this is closed.
  function read(self)
    while self.fd >= 0 do
      local ids, _, _ = sys.watch_read(self.fd)
      if self.fd < 0 then return end
      if ids == nil then
        self:restart()
      else
        self:take(ids)
      end
      if watch_also.wait(self.fd, nil) == nil then return end
    end
  end

  function close(self)
    local fd = self.fd
    if fd < 0 then return end
    self.fd = -1
    for i, told in ipairs(Mounts.watchers) do
      if told == self.told then
        table.remove(Mounts.watchers, i)
        break
      end
    end
    if self.reader ~= nil then self.reader!:cancel() end
    Poll.closing(fd)
    local _, _, _ = sys.close(fd)
    self.places, self.paths, self.count = {}, {}, 0
    self.changes:add(nil)
  end
end

local record name_watch
  type Watched = Watched
end

--- Returns what watches files from now on, in a task of [`Poll.run`]. Close it. Returns an errno if the system watches nothing for this
--- program, as in some sandboxes.
function name_watch.open(): (Watched) | (nil, integer)
  local fd, _, errno = sys.watch_open()
  if fd == nil then return nil, errno end
  local most = MOST
  if sys.WATCH_FILES_APART ~= 0 then
    local limits, _, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
    most = math.min(most, if limits ~= nil then limits.soft // 2 else 100 end)
  end
  local computed: mut {integer: boolean} = {}
  local root, _, _ = sys.lstat("/")
  for _, path in ipairs({ "/proc", "/sys", "/sys/fs/cgroup" }) do
    local st, _, _ = sys.lstat(path)
    if st ~= nil and root ~= nil and st.dev ~= root.dev then computed[st.dev] = true end
  end
  local made: Watched = { fd = fd, changes = changes.new(), most = most, computed = computed, places = {}, paths = {}, count = 0, restarts = 0, began = nil, reader = nil, told = nil }
  -- A mount or a bind puts other files at the paths.
  local function told() made:restart() end
  made.told = told
  table.insert(Mounts.watchers, told)
  made.reader = Poll.spawn(function()
    local _ <close> = Defer.new(function() made:close() end)
    made:read()
  end)
  return made
end

return name_watch
