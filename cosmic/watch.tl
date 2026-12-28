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
---   name of a file (a hard link) in a watched directory.
--- - A volume that is mounted over a path later, or taken from it: watch once the volumes are mounted.
--- - That a directory was removed, for as long as another program on Linux has it as its current directory.
---
--- [`Watch.open`] fails for the files of a [`cosmic.directory`], whose program tells of a change by a stream of its own; in a
--- sandbox without `isolate` file, which shows more names than it grants (ENOSYS): a test on Linux declares the grant
--- `{ calls = "nest" }`; and where the system can watch no more: Linux has a limit for
--- each user (ENOSPC, EMFILE), and macOS takes a descriptor for each file.

local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

local task_cancelled = assert(Waits.cancelled, "watch: cosmic.poll sets cancelled as it loads")

--- The most links on the way to a file, as on Linux.
local LINKS_MOST <const> = 40

--- One path that is watched.
local record Place
  --- The path as it was given.
  name: string
  --- The same, absolute, so that it stays where it was as the program changes its directory.
  path: string
  --- What the system watches for it, by number: true for what is told of each change, false for a directory or a link on the
  --- way, which is told of as it goes from its name.
  mut held: {integer: boolean}
  --- Whether nothing is there. What is watched then is the last directory of the path that is there.
  mut missing: boolean
  --- Whether what is watched may no longer be what the path leads to.
  mut stale: boolean
end

--- What is watched, as [`Watch.open`] gives it. Hold it in a `<close>` variable, or close it with `close`.
local class Watcher
  --- The system's queue of changes; -1 once closed. Leave it to the calls of this class.
  mut fd: integer
  --- What is watched for each path. Leave it to them too.
  places: {Place}

  --- Has the system watch what is at `place` now, and the way there. Each part is watched before it is looked at, so
  --- a change after the look is told.
  function hold(self, place: Place): (true) | (nil, Failure)
    local held: mut {integer: boolean} = {}
    --- Watches `path`: false where nothing is there.
    local function add(path: string, whole: boolean): (boolean) | (nil, Failure)
      local id, why, errno = sys.watch_add(self.fd, path, whole)
      if id ~= nil then
        held[id] = whole or held[id] == true
        return true
      end
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return false end
      -- A directory on the way that this user may pass but not read.
      if errno == sys.EACCES and not whole then return true end
      return nil, Failure.of_errno(errno, why, place.name)
    end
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
        local added, add_why = add(path, false)
        if added == nil then return nil, add_why end
        local st: sys.Stat? = nil
        if added then
          local there, why, errno = sys.lstat(path)
          if there == nil and errno ~= sys.ENOENT and errno ~= sys.ENOTDIR then
            return nil, Failure.of_errno(errno, why, place.name)
          end
          st = there
        end
        if st == nil then
          local waits, wait_why = add(if above == "" then "/" else above end, true)
          if waits == nil then return nil, wait_why end
          local came, _, _ = sys.lstat(path)
          place.missing = true
          return waits and came == nil
        end
        if st.kind == "link" then
          links = links + 1
          if links > LINKS_MOST then
            return nil, Failure.of_errno(sys.ELOOP, sys.errno_message(sys.ELOOP), place.name)
          end
          local target, _, _ = sys.readlink(path)
          if target == nil then return false end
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
      local added, add_why = add(path, true)
      if added == nil then return nil, add_why end
      if not added then return false end
      place.missing = false
      if sys.WATCH_FILES_APART == 0 then return true end
      local names, _, _ = sys.readdir(path)
      for name, kind in pairs(names or {}) do
        if kind == "file" then
          local file, file_why = add(above .. "/" .. name, true)
          if file == nil then return nil, file_why end
        end
      end
      return true
    end
    place.stale = true
    local before = place.held
    local done, why = follow()
    while done == false do
      done, why = follow()
    end
    -- What was watched before stays so where this failed.
    if done == nil then
      for id, whole in pairs(before) do
        held[id] = whole or held[id] == true
      end
    end
    place.held = held
    self:let_go(before)
    if done == nil then return nil, why end
    place.stale = false
    return true
  end

  --- Has the system watch no more what is in `before` and in no place now.
  function let_go(self, before: {integer: boolean})
    for id in pairs(before) do
      local used = false
      for _, place in ipairs(self.places) do
        used = used or place.held[id] ~= nil
      end
      -- One that was removed is out of the queue already.
      if not used then local _, _ = sys.watch_remove(self.fd, id) end
    end
  end

  --- The paths that changed since the last look.
  function look(self): ({string}) | (nil, Failure)
    local ids, why, errno = sys.watch_read(self.fd)
    if ids == nil then return nil, Failure.of_errno(errno, why) end
    local changed: mut {string} = {}
    local trouble: Failure? = nil
    for _, place in ipairs(self.places) do
      local came = false
      for _, id in ipairs(ids) do
        local whole = place.held[math.abs(id)]
        if id == 0 or (whole ~= nil and id < 0) then
          came, place.stale = true, true
        elseif whole == true then
          came = true
        end
      end
      local was_missing = place.missing
      if came and (was_missing or sys.WATCH_FILES_APART ~= 0) then place.stale = true end
      if place.stale then
        local held, hold_why = self:hold(place)
        if held == nil then
          trouble = hold_why
          continue
        end
        came = true
      end
      if came and not (was_missing and place.missing) then changed[#changed + 1] = place.name end
    end
    -- The next look comes to the trouble again.
    if trouble ~= nil and #changed == 0 then return nil, trouble end
    return changed
  end

  --- Waits until something changes, at most `timeout_ns` nanoseconds (no limit when nil), and returns the paths that
  --- did, as [`Watch.open`] was given them. In a task of [`Poll.run`] the other tasks run meanwhile. Nil and a Failure of
  --- kind "timeout" once the time is over, "cancelled" once the task is cancelled, and "closed" once this is closed; or one of the
  --- system, where a file that came may not be watched: the next wait tries again. One task at a time waits.
  function wait(self, timeout_ns?: integer): ({string}) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "watch", "timeout_ns", 2)
    local ends = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if self.fd < 0 then return nil, Failure.closed("the watch is closed") end
      local changed, why = self:look()
      if changed == nil then return nil, why end
      if #changed > 0 then return changed end
      local left = if ends ~= nil then math.max(ends - Clock.monotonic_ns(), 0) else nil end
      local ready, wait_why = Poll.readable(self.fd, left)
      if ready == nil then return nil, wait_why end
    end
  end

  --- Watches no more. A second close does nothing.
  function close(self)
    local fd = self.fd
    if fd < 0 then return end
    for _, place in ipairs(self.places) do
      local before = place.held
      place.held = {}
      self:let_go(before)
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
    places[i] = { name = name, path = path, held = {}, missing = false, stale = true }
  end
  local fd, why, errno = sys.watch_open()
  if fd == nil then return nil, Failure.of_errno(errno, why) end
  local watcher: Watch.Watcher = { fd = fd, places = places }
  for _, place in ipairs(places) do
    local held, hold_why = watcher:hold(place)
    if held == nil then
      watcher:close()
      return nil, hold_why
    end
  end
  return watcher
end

return Watch
