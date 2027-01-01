--- Waits for files to change, and does nothing until one does. [`Watch.open`] takes files and directories, and
--- `watch:wait()` returns those that changed:
---
---     Poll.run(function()
---       local watch <close> = assert(Watch.open({ "style.css", "views" }))
---       repeat
---         draw(Fs.read("style.css"), Fs.list("views"))
---       until watch:wait() == nil
---     end)
---
--- It is the same on Linux, on macOS, in a web page and in a [`cosmic.volume`], also where another program or another
--- worker of the page makes the change.
---
--- - A file changed where its bytes or its mode did, and where it was made, removed, or replaced by another, as an
---   editor does that writes a new file and renames it. It need not be there at first.
--- - A directory changed where a name in it came or went, and where a file in it changed. A directory in it is a name
---   alone: watch that one too for what is in it.
--- - A link stands for what it leads to, and leading elsewhere is a change.
---
--- No change is missed: one that comes between two waits, or while the program reads the files, ends the next wait at
--- once. Several changes can end one wait. A wait can also end for a file that is as it was, so look at what is there
--- rather than count the waits. A program that writes a file in place, as the shell's `>` does, makes it empty first
--- and then writes it, so a wait may end between the two; the next ends at once.
---
--- What is not told:
---
--- - A write through a memory map, a change that another machine makes on a network file system, and one through another
---   name of a file (a hard link) in a watched directory or through a link that is a name there.
--- - A volume that is mounted over a path later, or taken from it, and a bind there: watch once the volumes are mounted.
--- - On Linux, that a directory was removed, and what is made at its name after that, for as long as a program has the old
---   one open or as its current directory.
--- - On macOS, a write to a file in a watched directory that this user may not read.
---
--- [`Watch.open`] fails for the files of a [`cosmic.directory`], whose program can tell of a change by a
--- file of its own; in a sandbox without `isolate` file, which shows more names than it grants (ENOSYS): a test on Linux declares the grant
--- `{ calls = "nest" }`; and where the system can watch no more: Linux has a limit for
--- each user (ENOSPC, EMFILE), and macOS takes a descriptor for each file.

local Failure = require("cosmic.failure")
local Mounts = require("internal.cosmic.mounts")
local Poll = require("cosmic.poll")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")
local watch_also = require("internal.cosmic.watch_also")

local task_cancelled = assert(Waits.cancelled, "watch: cosmic.poll sets cancelled as it loads")

--- The most links on the way to a file, as on Linux.
local LINKS_MOST <const> = 40

--- How often a path that changes as it is followed is begun again. Beneath /proc are links that lead nowhere and yet are
--- there, which would be followed for ever.
local TRIES_MOST <const> = 40

--- One path that is watched.
local record Place
  --- The path as it was given.
  name: string
  --- The same, absolute, so that it stays where it was as the program changes its directory.
  path: string
  --- What the system watches for it, by number: true for what is told of each change, false for a directory or a link on the
  --- way, which is told of as it goes from its name.
  mut held: {integer: boolean}
  --- What was added of a new `held` that is not whole yet.
  mut adding: {integer: boolean}
  --- Whether nothing is there. What is watched then is the last directory of the path that is there.
  mut missing: boolean
  --- Whether a directory on the way is a union.
  mut joined: boolean
  --- Whether it changed and that was not told yet.
  mut came: boolean
  --- Whether what is watched may no longer be what the path leads to.
  mut stale: boolean
  --- Whether the program that serves the disk there has ended, which was told.
  mut lost: boolean
end

--- A task that looks at what `watcher` watches, until it is through or is ended.
local class Look
  watcher: Watcher

  function __close(self)
    local watcher = self.watcher
    watcher.looking = false
    if watcher.ended then watcher:close() end
  end
end

--- What is watched, as [`Watch.open`] gives it. Hold it in a `<close>` variable, or close it with `close`.
local class Watcher
  --- The system's queue of changes; -1 once closed. Leave it to the calls of this class.
  mut fd: integer
  --- What is watched for each path. Leave it to them too.
  places: {Place}
  --- The number of each file that has a descriptor of its own, on macOS, by what the file is. So one that is still
  --- there is not opened again.
  apart: mut {string: integer}
  --- What the file of each of those numbers is.
  known: mut {integer: string}
  --- Whether a task looks at what changed, which can wait for a volume.
  mut looking: boolean
  --- Whether a volume may have changed while the last look waited for another one, which wakes only who waits for the queue.
  mut unsure: boolean
  --- Whether it is to be closed as that task is through.
  mut ended: boolean

  --- Has the system watch what is at `place` now, and the way there. Each part is watched before it is looked at, so
  --- a change after the look is told.
  function hold(self, place: Place): (true) | (nil, Failure)
    local held: mut {integer: boolean} = {}
    place.adding = held
    --- Watches `path`, and returns its number: 0 where nothing is there, or it may not be watched and is not `needed`.
    local function add(path: string, whole: boolean, needed: boolean): (integer) | (nil, Failure)
      local id, why, errno = self:number(path, whole)
      if id ~= nil then
        held[id] = whole or held[id] == true
        return id
      end
      if errno == sys.ENOENT or errno == sys.ENOTDIR or ((errno == sys.EACCES or errno == sys.EPERM) and not needed) then
        return 0
      end
      return nil, Failure.of_errno(errno, why, place.name)
    end
    --- As `add`, for each directory of the union at `path`, and for the files in each that the system tells of apart.
    --- Returns the number of the first one.
    local function add_all(path: string, files: boolean): (integer) | (nil, Failure)
      local mounted = Mounts.now
      local parts = if mounted ~= nil then mounted.union(path) else nil end
      local first: integer? = nil
      for _, part in ipairs(parts or { path }) do
        local id, why = add(part, true, first == nil)
        if id == nil then return nil, why end
        first = first or id
        -- A volume, whose numbers are above the system's, tells of the files in a directory.
        if not files or id == 0 or sys.WATCH_FILES_APART == 0 or id > 0xffffffff then continue end
        local names, _, _ = sys.readdir(part)
        for name, kind in pairs(names or {}) do
          if kind == "file" then
            local file, file_why = add((if part == "/" then "" else part end) .. "/" .. name, true, false)
            if file == nil then return nil, file_why end
          end
        end
      end
      return first or 0
    end
    place.joined = false
    --- True where the whole path was followed, and false where that has to begin again.
    local function follow(): (boolean) | (nil, Failure)
      local parts: mut {string} = {}
      for part in place.path:gmatch("[^/]+") do
        parts[#parts + 1] = part
      end
      local at, links = 1, 0
      local above = ""
      while at <= #parts do
        local part = parts[at]!
        at = at + 1
        if part == "." then continue end
        if part == ".." then
          above = above:match("^(.*)/") or ""
          continue
        end
        local path = above .. "/" .. part
        -- One on the way may be a directory that this user may pass but not read.
        local added, add_why = add(path, false, false)
        if added == nil then return nil, add_why end
        -- A name that comes in one directory of a union can hide that of another.
        if Mounts.now ~= nil and at <= #parts and Mounts.now!.union(path) ~= nil then
          local all, all_why = add_all(path, false)
          if all == nil then return nil, all_why end
          place.joined = true
        end
        local st, why, errno = sys.lstat(path)
        if st == nil and errno ~= sys.ENOENT and errno ~= sys.ENOTDIR then
          return nil, Failure.of_errno(errno, why, place.name)
        end
        if st == nil then
          local waits, wait_why = add_all(if above == "" then "/" else above end, false)
          if waits == nil then return nil, wait_why end
          local came, _, _ = sys.lstat(path)
          place.missing = true
          return waits ~= 0 and came == nil
        end
        if st.kind == "link" then
          links = links + 1
          if links > LINKS_MOST then
            return nil, Failure.of_errno(sys.ELOOP, sys.errno_message(sys.ELOOP), place.name)
          end
          local target, link_why, link_errno = sys.readlink(path)
          if target == nil then
            if link_errno == sys.ENOENT or link_errno == sys.EINVAL then return false end
            return nil, Failure.of_errno(link_errno, link_why, place.name)
          end
          local rest: mut {string} = {}
          for one in target:gmatch("[^/]+") do
            rest[#rest + 1] = one
          end
          for later = at, #parts do
            rest[#rest + 1] = parts[later]!
          end
          if target:sub(1, 1) == "/" then above = "" end
          parts, at = rest, 1
        else
          above = path
        end
      end
      local path = if above == "" then "/" else above end
      local added, add_why = add_all(path, true)
      if added == nil then return nil, add_why end
      if added == 0 then return false end
      place.missing = false
      return true
    end
    place.stale = true
    local before = place.held
    local function followed(): (true) | (nil, Failure)
      for _ = 1, TRIES_MOST do
        local done, why = follow()
        if done == nil then return nil, why end
        if done then return true end
      end
      return nil, Failure.of_errno(sys.ENOENT, sys.errno_message(sys.ENOENT), place.name)
    end
    local done, why = followed()
    place.adding = {}
    -- What was watched before stays so where this failed.
    if done == nil then
      self:let_go(held)
      return nil, why
    end
    place.held = held
    self:let_go(before)
    place.stale = false
    return true
  end

  --- The number by which the system tells of `path`, where on macOS a file that is watched already keeps the one it has.
  function number(self, path: string, whole: boolean): (integer) | (nil, string, integer)
    if sys.WATCH_FILES_APART == 0 then return sys.watch_add(self.fd, path, whole) end
    local function file(st: sys.Stat): string
      return ("%d %d %s"):format(st.dev, st.ino, tostring(whole))
    end
    for _ = 1, TRIES_MOST do
      local there, there_why, there_errno = sys.lstat(path)
      if there == nil then return nil, there_why, there_errno end
      local before = self.apart[file(there)]
      if before ~= nil then return before end
      local id, why, errno = sys.watch_add(self.fd, path, whole)
      if id == nil then return nil, why, errno end
      -- One of a volume has no descriptor.
      if id > 0xffffffff then return id end
      -- The system opens the file and then watches it. If another takes its place between the two, nothing tells of it. So the
      -- file that is watched has to be the one at the path still.
      local st, _, _ = sys.fstat(id)
      local now, _, _ = sys.lstat(path)
      if st ~= nil and now ~= nil and file(st) == file(now) then
        self.known[id] = file(st)
        self.apart[file(st)] = id
        return id
      end
      local _, _ = sys.watch_remove(self.fd, id)
    end
    return nil, sys.errno_message(sys.ENOENT), sys.ENOENT
  end

  --- Has the system watch no more what is in `before` and in no place now.
  function let_go(self, before: {integer: boolean})
    for id in pairs(before) do
      local used = false
      for _, place in ipairs(self.places) do
        used = used or place.held[id] ~= nil
      end
      -- One that was removed is out of the queue already.
      if not used then
        local name = self.known[id]
        self.known[id] = nil
        if name ~= nil and self.apart[name] == id then self.apart[name] = nil end
        local _, _ = sys.watch_remove(self.fd, id)
      end
    end
  end

  --- The paths that changed since the last look.
  function look(self): ({string}) | (nil, Failure)
    local ids, why, errno = sys.watch_read(self.fd)
    if ids == nil then return nil, Failure.of_errno(errno, why) end
    -- All is noted before the first wait for a volume: a task that is ended there leaves it for the next look.
    for _, place in ipairs(self.places) do
      for _, id in ipairs(ids) do
        local whole = place.held[math.abs(id)]
        if id == 0 or (whole ~= nil and id < 0) then
          place.came, place.stale = true, true
        elseif whole == true then
          place.came = true
        end
      end
      if place.came and (place.missing or place.joined or sys.WATCH_FILES_APART ~= 0) then
        place.stale = true
      end
    end
    local trouble: Failure? = nil
    self.unsure = false
    for _, place in ipairs(self.places) do
      if place.stale then
        local was_missing, was_lost = place.missing, place.lost
        -- A disk that stays lost is no reason to look again at once.
        if not was_lost then self.unsure = true end
        local held, hold_why = self:hold(place)
        place.lost = held == nil and (hold_why.errno == sys.ECONNREFUSED or hold_why.errno == sys.ECONNRESET)
        if held == nil then
          if not (was_lost and place.lost) then trouble = hold_why end
        else
          place.came = not (was_missing and place.missing)
        end
      end
    end
    local changed: mut {string} = {}
    for _, place in ipairs(self.places) do
      if place.came and not place.stale then
        place.came = false
        changed[#changed + 1] = place.name
      end
    end
    -- The next look comes to the trouble again.
    if trouble ~= nil and #changed == 0 then return nil, trouble end
    return changed
  end

  --- The same, during which a `close` of another task waits.
  function watched_look(self): ({string}) | (nil, Failure)
    self.looking = true
    local _ <close>: Look = { watcher = self }
    local changed, why = self:look()
    if changed == nil then return nil, why end
    return changed
  end

  --- Waits until the system has something to tell, or a program that serves a disk has.
  function readable(self, timeout_ns: integer?): (true) | (nil, Failure)
    local also = watch_also.fds[self.fd]
    if also == nil then return Poll.readable(self.fd, timeout_ns) end
    local fds, events: mut {integer}, mut {integer} = { self.fd }, { sys.POLLIN }
    for _, fd in ipairs(also) do
      fds[#fds + 1], events[#events + 1] = fd, sys.POLLIN
    end
    local had, why = Poll.wait_any(fds, events, timeout_ns)
    if had == nil then return nil, why end
    return true
  end

  --- Waits until something changes, at most `timeout_ns` nanoseconds (no limit when nil), and returns the paths that
  --- did, as [`Watch.open`] was given them. Where another program is writing in a volume, this first waits until that one is
  --- through, also past `timeout_ns`, and fails after a minute. In a task of [`Poll.run`] the other tasks run meanwhile. Nil and a Failure of
  --- kind "timeout" once the time is over, "cancelled" once the task is cancelled, and "closed" once this is closed; or one of the
  --- system, where a file that came may not be watched: the next wait tries again. That the program which serves a disk has ended is
  --- such a failure once, and the next wait is for the other paths. One task at a time waits.
  function wait(self, timeout_ns?: integer): ({string}) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "watch", "timeout_ns", 2)
    local ends = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
    -- Whether the time is over, so that this look is the last.
    local over = false
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if self.fd < 0 then return nil, Failure.closed("the watch is closed") end
      local changed, why = self:watched_look()
      if changed ~= nil and #changed > 0 then return changed end
      if task_cancelled() or self.fd < 0 then continue end
      if changed == nil then return nil, why end
      if over then return nil, Failure.timeout() end
      local left = if ends ~= nil then math.max(ends - Clock.monotonic_ns(), 0) else nil end
      -- Where the last look is not sure, the other tasks run once and then it looks again.
      local ready, wait_why = self:readable(if self.unsure then 0 else left end)
      if ready == nil and not (self.unsure and wait_why.kind == "timeout") then
        return nil, wait_why
      end
      over = left == 0
    end
  end

  --- Watches no more. A second close does nothing.
  function close(self)
    local fd = self.fd
    if fd < 0 then return end
    -- The task that looks closes it once it is through.
    if self.looking then
      self.ended = true
      return
    end
    for _, place in ipairs(self.places) do
      local before = place.held
      local adding = place.adding
      place.held, place.adding = {}, {}
      self:let_go(before)
      self:let_go(adding)
    end
    self.fd = -1
    Poll.closing(fd)
    local _, _ = sys.close(fd)
  end

  function __close(self)
    self:close()
  end
end

local record Watch
  --- What is watched, as [`Watch.open`] gives it.
  type Watcher = Watcher
  --- One path of a [`Watch.Watcher`].
  type Place = Place
end

--- Watches each file or directory in `paths`. What changes from now on ends a [`Watch.Watcher.wait`]. Read the files after
--- this rather than before, so that no change comes in between.
function Watch.open(paths: {string}): (Watch.Watcher) | (nil, Failure)
  if #paths == 0 then error("watch: Watch.open needs a path to watch", 2) end
  local places: mut {Place} = {}
  for i, name in ipairs(paths) do
    if name == "" then error("watch: a path is empty", 2) end
    local path = name
    if name:sub(1, 1) ~= "/" then
      local here, why, errno = sys.getcwd()
      if here == nil then return nil, Failure.of_errno(errno, why, name) end
      path = here .. "/" .. name
    end
    places[i] = { name = name, path = path, held = {}, adding = {}, came = false, missing = false, joined = false, stale = true, lost = false }
  end
  local fd, why, errno = sys.watch_open()
  if fd == nil then return nil, Failure.of_errno(errno, why) end
  local watcher: Watch.Watcher = { fd = fd, places = places, apart = {}, known = {}, looking = true, unsure = false, ended = true }
  -- Closed unless all of it is watched.
  local _ <close>: Look = { watcher = watcher }
  for _, place in ipairs(places) do
    local held, hold_why = watcher:hold(place)
    if held == nil then
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      return nil, hold_why
    end
  end
  watcher.ended = false
  return watcher
end

return Watch
