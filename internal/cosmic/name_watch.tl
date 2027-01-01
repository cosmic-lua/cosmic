--- Internal: tells which of the files that [`./internal/cosmic/name_tree.tl`] gave to another program changed since, so that
--- a cache there ([`./internal/cosmic/cache_tree.tl`]) keeps the others.
---
--- Each folder that was asked for is watched, and each one on the way to it, whose name can go. The system says only which
--- folder changed, so all in that folder counts as changed. On macOS a folder does not tell of the bytes of its files, so each file that
--- was asked for is watched too.

local changes = require("internal.cosmic.changes")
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

--- What is watched for a path.
local record Place
  --- Its numbers in the queue. It has several if it is a union.
  ids: {integer}
  --- Whether all changes are told, and not only that its name went.
  whole: boolean
end

local class Watched
  --- The system's queue of changes; -1 once closed.
  mut fd: integer
  changes: changes.Count
  most: integer
  --- The devices whose files change with no sign, such as that of `/proc`.
  computed: {integer: boolean}
  mut places: mut {string: Place}
  --- The paths that each number is watched for.
  mut paths: mut {integer: mut {string: boolean}}
  mut count: integer
  mut reader?: Poll.Task
  --- What [`Mounts.watchers`] has of this.
  mut told?: function()

  --- Has the queue tell of `path` itself. Returns its number, or an errno.
  function add(self, path: string, whole: boolean): (integer) | (nil, integer)
    for _ = 1, TRIES do
      local id, _, errno = sys.watch_add(self.fd, path, whole)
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

  --- Watches `path`, which is no link, and each folder on the way there. Returns false if that cannot be.
  function covers(self, path: string, whole: boolean): boolean
    local place = self.places[path]
    if place ~= nil and (place.whole or not whole) then return true end
    if self.fd < 0 then return false end
    if path ~= "/" and not self:covers(FileTree.parent_of(path), false) then return false end
    if self.count >= self.most then
      self:restart()
      return false
    end
    local mounted = Mounts.now
    local ids: mut {integer} = {}
    for _, part in ipairs((if mounted ~= nil then mounted.union(path) else nil end) or { path }) do
      local id, errno = self:add(part, whole)
      if id ~= nil then
        ids[#ids + 1] = id
      elseif errno == sys.ENOSPC or errno == sys.EMFILE or errno == ENFILE or errno == sys.ENOMEM then
        self:restart()
        return false
      elseif whole or (errno ~= sys.EACCES and errno ~= sys.EPERM) then
        -- Who may pass a folder but not read it is not told if its name goes.
        return false
      end
    end
    for _, id in ipairs(ids) do
      local paths = self.paths[id] or {}
      paths[path] = true
      self.paths[id] = paths
    end
    self.places[path] = { ids = ids, whole = whole }
    if place ~= nil then
      self:release(place, path)
    else
      self.count = self.count + 1
    end
    return true
  end

  --- Watches `path` no more.
  function drop(self, path: string)
    local place = self.places[path]
    if place == nil then return end
    self.places[path] = nil
    self.count = self.count - 1
    self:release(place, path)
  end

  --- Takes the numbers of `place` that `path` has no more out of the queue, unless another path has them.
  function release(self, place: Place, path: string)
    local now = self.places[path]
    local keeps: mut {integer: boolean} = {}
    if now ~= nil then
      for _, id in ipairs(now.ids) do
        keeps[id] = true
      end
    end
    for _, id in ipairs(place.ids) do
      local paths = self.paths[id]
      if paths == nil or keeps[id] == true then continue end
      paths[path] = nil
      if next(paths) == nil then
        self.paths[id] = nil
        local _, _, _ = sys.watch_remove(self.fd, id)
      end
    end
  end

  --- Watches nothing of what it did, and tells that all can have changed.
  function restart(self)
    for id in pairs(self.paths) do
      local _, _, _ = sys.watch_remove(self.fd, id)
    end
    self.places, self.paths, self.count = {}, {}, 0
    self.changes:add(nil)
  end

  --- Tells of what the queue has.
  function take(self, ids: {integer})
    local all: mut {FileTree.Change} = {}
    local gone: mut {string} = {}
    for _, id in ipairs(ids) do
      if id == 0 then
        self:restart()
        return
      end
      for path in pairs(self.paths[math.abs(id)] or {}) do
        local st: sys.Stat? = nil
        if id > 0 and sys.WATCH_FILES_APART ~= 0 then
          local found, _, _ = sys.lstat(path)
          st = found
        end
        all[#all + 1] = { path = path, what = if id < 0 then "name" elseif st ~= nil and st.kind ~= "dir" then "file" else "folder" end }
        if id < 0 then gone[#gone + 1] = path end
      end
    end
    -- What is below it has other paths now, or none.
    for _, path in ipairs(gone) do
      local below: mut {string} = {}
      for other in pairs(self.places) do
        if other == path or other:sub(1, #path + 1) == path .. "/" then
          below[#below + 1] = other
        end
      end
      for _, other in ipairs(below) do
        self:drop(other)
      end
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
  local made: Watched = { fd = fd, changes = changes.new(), most = most, computed = computed, places = {}, paths = {}, count = 0, reader = nil, told = nil }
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
