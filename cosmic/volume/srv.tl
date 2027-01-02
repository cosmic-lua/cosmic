--- @public
--- The files of a [`cosmic.volume`] as they were at earlier times, as files: the `/n/dump` of Plan 9. A folder for each snapshot
--- has the date, and in it each file has the path that it has today. So `/home/plan.md` of 31 December is
--- `/n/dump/2026/1231/home/plan.md`, if the files are mounted at `/n/dump`.
---
---     assert(Dump.run("dump", "/home"))
---
--- takes a snapshot of the volume that is mounted at `/home` each day, and serves the files at [`Service.socket`] of `dump` until
--- a signal ends the program. [`Dump.open`] gives the same files as a part for [`cosmic.directory`].
---
--- A snapshot stays until somebody removes its folder, and it keeps what was deleted or changed since. [`Dump.Options`] can leave
--- files out.
---
--- `README` there says what each file is ([`Service.readme`]).

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type MountedFiles = require("internal.cosmic.mounted_files")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")
local Volume = require("cosmic.volume")

--- The file `README`. `AT` is the directory of the volume.
local README <const> = [[
The files of AT as they were on earlier days.

# Files

    YYYY/MMDD/    a snapshot of that day, with each file at its whole path. Nothing in it changes.
                  Some services make the first one of each day at its start. MMDD1, MMDD2 and so on are later ones of that day
    new           takes the whole path of a file, and a read then gives the path of its copy in the newest snapshot. This
                  makes a snapshot first if the newest one does not have the file as it is now. An empty line always
                  makes one, and a read then gives its folder
    copy          takes the whole path of a new file, and writes a copy of the disk to it: all files, also those that the
                  snapshots leave out, and the snapshots. The program that has the disk makes the file, so the path is
                  one of that program, and not on this disk. An encrypted disk has an encrypted copy, with the same key.
                  A read then gives the path, once the copy is complete. All of the disk waits until then

A snapshot costs nothing when it is made. After that it keeps what is deleted or changed, also if that was a secret. The next
snapshot compresses it, and keeps equal parts of files once. To free that space, remove the folder of the snapshot.

A link is what it leads to in the same snapshot. It is missing if that is not there, or if it is a folder that the link is in.

# Examples

    ls 2026                                  the days of a year with a snapshot
    diff 2026/1231AT/plan.md AT/plan.md      what changed since that day
    cp 2026/1231AT/plan.md AT/plan.md        brings the old text back
    { echo AT/plan.md >&0; cat; } <> new     keeps the file as it is now
    rm -r 2026/1231                          deletes the snapshot
    { echo /backup/disk.db >&0; cat; } <> copy    makes a backup
]]

--- The most snapshots that stay open while no program reads them.
local IDLE <const> = 4
--- The most links that a path can lead through.
local LINKS <const> = 40
--- The longest time until the service looks at the date again. A computer that sleeps does not count the time.
local LOOK <const> = Clock.seconds(600)

--- An errno that [`cosmic.sys`] does not name. Linux, macOS and WASI's libc agree on it.
local EROFS <const> = 30

--- A snapshot that is open.
local record Past
  volume: Volume.Open
  --- The number of files that programs have open in it, and of calls that use it now.
  mut users: integer
  --- The number of the last use.
  mut used: integer
end

--- What a path leads to.
local record Place
  --- The path of today without links.
  whole: string
  node: MountedFiles.Node
end

--- The snapshots that have a date as their name.
local record Dated
  --- By year, and by the rest of the name.
  years: {string: {string: Volume.Snapshot}}
  newest?: Volume.Snapshot
end

local record Dump
  --- What [`Dump.open`] takes.
  record Options
    --- Files and folders of the volume that no snapshot has, such as "/cache" ([`Volume.Open.snapshot`]). These paths begin at
    --- the top of the volume.
    without?: {string}
    --- The zone for the dates. If nil, the one of this computer, or UTC if it has none.
    zone?: Time.Zone
  end
  --- The snapshots of one volume.
  record Open
    --- The files.
    at: Service.At
    --- Makes the snapshot of each day until its task is cancelled.
    daily: function()
    --- Closes the volume. The mount stays.
    close: function()
  end
end

--- Returns the parts of `path`.
local function parts_of(path: string): mut {string}
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  return parts
end

--- Opens the snapshots of the volume that is mounted at `directory`, such as `/home`. Returns nil and a Failure if no volume is mounted there that
--- [`Volume.mounted`] can open.
function Dump.open(directory: string, options?: Dump.Options): (Dump.Open) | (nil, Failure)
  local none: {string} = {}
  local without = if options ~= nil then options.without or none else none end
  for _, path in ipairs(without) do
    if path:find("^/.*[^/]$") == nil then
      return nil, Failure.new("write a path to leave out as /cache, with no / at its end", path)
    end
  end
  local root, unreal, errno_of_root = sys.realpath(directory)
  if root == nil then return nil, Failure.of_errno(errno_of_root, unreal, directory) end
  local volume, unopened = Volume.mounted(directory)
  if volume == nil then return nil, unopened end
  local here, _ = Time.local_zone()
  local zone = (if options ~= nil then options.zone else nil end) or here or Time.UTC
  local open: mut {integer: Past} = {}
  local uses = 0
  local turn = Poll.lock("another snapshot is made")

  --- Returns the snapshots that have a date as their name, and the newest of them.
  local function dated(): (Dated) | (nil, Failure)
    local all, why = volume:snapshots()
    if all == nil then return nil, why end
    local years: mut {string: mut {string: Volume.Snapshot}} = {}
    local newest: Volume.Snapshot? = nil
    for _, one in ipairs(all) do
      local year, day = one.name:match("^(%d%d%d%d)/(%d%d%d%d%d*)$")
      if year == nil or day == nil then continue end
      local days = years[year] or {}
      years[year] = days
      days[day] = one
      newest = one
    end
    return { years = years, newest = newest }
  end

  --- Closes the snapshots that were not used for the longest time, until `most` unused ones are open.
  local function trim(most: integer)
    while true do
      local count, oldest: integer, integer? = 0, nil
      for id, past in pairs(open) do
        if past.users > 0 then continue end
        count = count + 1
        if oldest == nil or past.used < open[oldest]!.used then oldest = id end
      end
      if count <= most or oldest == nil then return end
      local past = open[oldest]!
      open[oldest] = nil
      local _, _ = past.volume:close()
    end
  end

  --- Ends one use of `past`.
  local function leave(past: Past)
    past.users = past.users - 1
    trim(IDLE)
  end

  --- Returns the snapshot `id`, for one use that [`leave`] ends.
  local function enter(id: integer): (Past) | (nil, Failure)
    local past = open[id]
    if past == nil then
      local opened, why = volume:at(id)
      if opened == nil then return nil, why end
      -- Another task can have opened it meanwhile.
      past = open[id]
      if past == nil then
        past = { volume = opened, users = 0, used = 0 }
        open[id] = past
      else
        local _, _ = opened:close()
      end
    end
    uses = uses + 1
    past.users, past.used = past.users + 1, uses
    return past
  end

  --- Returns what the name `name` in the folder `from` leads to, after the links. Both paths are those of today. Returns false if nothing of the
  --- volume is there.
  local function step(files: MountedFiles.Files, from: string, name: string): (Place | false) | (nil, Failure)
    local left, whole, links, at = { name }, from, 0, 1
    while true do
      local node: MountedFiles.Node? = nil
      if Fs.within(whole, root) then
        local found, why, errno = files:find(if whole == root then "/" else whole:sub(#root + 1) end)
        if found == nil then
          if errno == sys.ENOENT then return false end
          return nil, Failure.of_errno(errno, why, whole)
        end
        node = found
      elseif not Fs.within(root, if whole == "" then "/" else whole end) then
        -- A link out of the volume leads to no file of a snapshot.
        return false
      end
      if node ~= nil and node.kind == "link" then
        links = links + 1
        if links > LINKS then return nil, Failure.system(sys.ELOOP, whole) end
        local target = node.target
        if target:sub(1, 1) == "/" then
          if Fs.within(target, directory) then
            target = root .. "/" .. target:sub(#directory + 1)
          end
          whole = ""
        else
          whole = whole:match("^(.*)/[^/]*$") or ""
        end
        local on = parts_of(target)
        for i = at, #left do
          on[#on + 1] = left[i]!
        end
        left, at = on, 1
      elseif at > #left then
        if node == nil then return false end
        return { whole = whole, node = node }
      elseif node ~= nil and node.kind ~= "dir" then
        return false
      end
      local part = left[at]
      if part ~= nil then
        at = at + 1
        if part == ".." then
          whole = whole:match("^(.*)/[^/]*$") or ""
        elseif part ~= "." then
          whole = whole .. "/" .. part
        end
      end
    end
  end

  --- Returns what is at `path` of the files of a volume, after the links on the way. Returns false if nothing is there. A link to a folder that the path
  --- was in already leads nowhere, because a program that reads all folders would never come to an end.
  local function find(files: MountedFiles.Files, path: string): (MountedFiles.Node | false) | (nil, Failure)
    local node, why, errno = files:find(if path == "" then "/" else path end)
    if node ~= nil and node.kind ~= "link" then return node end
    if node == nil and errno ~= sys.ENOENT then return nil, Failure.of_errno(errno, why, path) end
    local whole = root
    local seen: mut {string: boolean} = { [root] = true }
    local last: MountedFiles.Node | false = false
    for _, name in ipairs(parts_of(path)) do
      local place, unfound = step(files, whole, name)
      if place == nil then return nil, unfound end
      if place == false or seen[place.whole] == true then return false end
      whole, last = place.whole, place.node
      seen[whole] = true
    end
    return last
  end

  --- Returns the file `node` of the snapshot `id`.
  local function file_of(id: integer, node: MountedFiles.Node): Directory.File
    return {
      mode = node.mode & 0x16d,
      size = function(): integer return node.size end,
      modified = function(): integer return node.modified end,
      open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
        if how.writes then return nil, Failure.system(EROFS) end
        local past, why = enter(id)
        if past == nil then return nil, why end
        return {
          read = function(at: integer, count: integer): (string) | (nil, Failure)
            local data, unread, errno = past.volume.files:read(node.id, at, count)
            if data == nil then return nil, Failure.of_errno(errno, unread) end
            return data
          end,
          close = function(_: boolean): true
            leave(past)
            return true
          end,
        }
      end,
    }
  end

  --- Returns what the snapshot `one` has at `path`, one of today without the first slash.
  local function of_past(one: Volume.Snapshot, path: string): Directory.File?
    local whole = "/" .. path
    if not Fs.within(whole, root) then
      -- The folders above the volume lead to it.
      if not Fs.within(root, whole) then return nil end
      local name = parts_of(root:sub(#whole + 1))[1]
      return { names = function(): {string} return { name! } end, modified = function(): integer
        return one.taken
      end }
    end
    local past, why = enter(one.id)
    if past == nil then error(tostring(why), 0) end
    local _ <close> = Defer.new(function() leave(past) end)
    local node, unfound = find(past.volume.files, whole:sub(#root + 1))
    if node == nil then error(tostring(unfound), 0) end
    if node == false then return nil end
    if node.kind ~= "dir" then return file_of(one.id, node) end
    return {
      modified = function(): integer return node.modified end,
      names = function(): ({string}) | (nil, Failure)
        local its, unopened_again = enter(one.id)
        if its == nil then return nil, unopened_again end
        local _ <close> = Defer.new(function() leave(its) end)
        local listed, unlisted, errno = its.volume.files:list(node.path or "/")
        if listed == nil then return nil, Failure.of_errno(errno, unlisted) end
        local names: mut {string} = {}
        for name in pairs(listed) do
          names[#names + 1] = name
        end
        return names
      end,
    }
  end

  local packing = false

  --- Compresses what the snapshots keep, in a task of its own. What fails now, such as on a full disk, goes with the next snapshot.
  local function pack()
    if packing then return end
    packing = true
    local _ = Poll.spawn(function()
      local _ <close> = Defer.new(function() packing = false end)
      local _, _ = volume:pack()
    end)
  end

  --- Makes a snapshot with the date as its name.
  local function take(years: {string: {string: Volume.Snapshot}}): (Volume.Snapshot) | (nil, Failure)
    local date = Time.format_date(Clock.now_ns(), zone)
    local year, day = date:sub(1, 4), date:sub(6, 7) .. date:sub(9, 10)
    local last = -1
    for name in pairs(years[year] or {}) do
      if name:sub(1, 4) == day then
        last = math.max(last, math.tointeger(tonumber(name:sub(5))) or 0)
      end
    end
    local taken, untaken = volume:snapshot(year .. "/" .. day .. (if last < 0 then "" else tostring(last + 1) end), without)
    if taken == nil then return nil, untaken end
    pack()
    return taken
  end

  --- Returns the path of the copy of `text`, a path of today, and makes a snapshot if the newest one does not have it. For
  --- "", makes a snapshot and returns its folder.
  local function keep(text: string): (string) | (nil, Failure)
    local held, unheld = turn:acquire()
    if held == nil then return nil, unheld end
    local _ <close> = Defer.new(function() turn:release() end)
    local found, undated = dated()
    if found == nil then return nil, undated end
    local years, newest = found.years, found.newest
    if text == "" then
      local taken, why = take(years)
      if taken == nil then return nil, why end
      return taken.name
    end
    if text:sub(1, 1) ~= "/" then
      return nil, Failure.new("write the whole path of a file, such as " .. root .. "/plan.md")
    end
    local path, unreal_path = sys.realpath(text)
    -- In words, because an errno would seem to be about the file `new`.
    if path == nil then return nil, Failure.new(text .. ": " .. unreal_path) end
    if not Fs.within(path, root) then
      return nil, Failure.new(text .. " is not in " .. directory .. ", so no snapshot has it")
    end
    local inner = path:sub(#root + 1)
    for _, out in ipairs(without) do
      if Fs.within(inner, out) then return nil, Failure.new("the snapshots leave out " .. text) end
    end
    local now, why, errno = volume.files:find(if inner == "" then "/" else inner end)
    if now == nil then return nil, Failure.of_errno(errno, why, text) end
    if now.kind ~= "file" then return nil, Failure.new(text .. " is not a file") end
    if newest ~= nil then
      local past, unentered = enter(newest.id)
      if past == nil then return nil, unentered end
      local _ <close> = Defer.new(function() leave(past) end)
      local was, _, _ = past.volume.files:find(inner)
      -- Each change of a file moves `changed` on.
      if was ~= nil and was.id == now.id and was.changed == now.changed and was.size == now.size then
        return newest.name .. path
      end
    end
    local taken, untaken = take(years)
    if taken == nil then return nil, untaken end
    return taken.name .. path
  end

  --- Writes a copy of the volume to the new file `text`, and returns its path.
  local function copy(text: string): (string) | (nil, Failure)
    if text:sub(1, 1) ~= "/" then
      return nil, Failure.new("write the whole path of a new file, such as /backup/disk.db")
    end
    local copied, why = volume:copy(text)
    -- In words, because an errno would seem to be about the file `copy`.
    if copied == nil then return nil, Failure.new(tostring(why)) end
    return text
  end

  --- Deletes the snapshot `year`/`day`.
  local function remove(year: string, day: string): (true) | (nil, Failure)
    local found, why = dated()
    if found == nil then return nil, why end
    local one = (found.years[year] or {})[day]
    if one == nil then return nil, Failure.system(sys.ENOENT, day) end
    local past = open[one.id]
    -- A program that still reads it finds no more files in it.
    if past ~= nil and past.users == 0 then
      open[one.id] = nil
      local _, _ = past.volume:close()
    end
    return volume:drop(one.id)
  end

  --- Returns what is at `path`, which begins with a year. Programs look up each part of a path, so this asks for one row and not for all snapshots.
  local function snapshots(path: string): Directory.File?
    local year, day, rest = path:match("^(%d%d%d%d)/?([^/]*)/?(.*)$")
    if year == nil or day == nil or day:find("^%d*$") == nil then return nil end
    local row, why = volume.files.db:one("SELECT id, name, taken FROM snapshot WHERE name GLOB ?1 LIMIT 1", { year .. "/" .. (if day == "" then "[0-9]*" else day end) })
    if row == nil then
      if why ~= nil then error(tostring(why), 0) end
      return nil
    end
    if day ~= "" then
      return of_past({ id = row:integer(1), name = row:text(2), taken = row:integer(3) }, rest or "")
    end
    return {
      names = function(): ({string}) | (nil, Failure)
        local found, undated = dated()
        if found == nil then return nil, undated end
        local names: mut {string} = {}
        for name in pairs(found.years[year] or {}) do
          names[#names + 1] = name
        end
        return names
      end,
      remove = function(name: string): (true) | (nil, Failure) return remove(year, name) end,
    }
  end

  --- Returns a file that takes a path and gives the one that `makes` returns.
  local function takes(makes: function(text: string): (string) | (nil, Failure)): Service.At
    return Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local path, why = makes((text:gsub("\n$", "")))
      if path == nil then return nil, why end
      local log = Service.log()
      log:append(path .. "\n")
      log:finish()
      return log
    end, function(): Service.Log? return nil end)
  end

  local top = Service.folder({
    README = Service.readme((README:gsub("AT", (root:gsub("%%", "%%%%"))))),
    new = takes(keep),
    copy = takes(copy),
  }, {
    names = function(): ({string}) | (nil, Failure)
      local found, why = dated()
      if found == nil then return nil, why end
      local names: mut {string} = {}
      for year in pairs(found.years) do
        names[#names + 1] = year
      end
      return names
    end,
    find = function(year: string): Service.At?
      if year:find("^%d%d%d%d$") == nil then return nil end
      return function(path: string): Directory.File?
        return snapshots(year .. (if path == "" then "" else "/" .. path end))
      end
    end,
  })

  local function daily()
    repeat
      local held, _ = turn:acquire()
      if held == nil then return end
      do
        local _ <close> = Defer.new(function() turn:release() end)
        local date = Time.format_date(Clock.now_ns(), zone)
        -- After a failure, such as on a full disk, the next look tries again.
        local found, _ = dated()
        if found ~= nil then
          local taken = false
          for day in pairs(found.years[date:sub(1, 4)] or {}) do
            taken = taken or day:sub(1, 4) == date:sub(6, 7) .. date:sub(9, 10)
          end
          if not taken then local _, _ = take(found.years) end
        end
      end
    until Clock.sleep(LOOK) == nil
  end

  return { at = top, daily = daily, close = function()
    for _, past in pairs(open) do
      local _, _ = past.volume:close()
    end
    open = {}
    local _, _ = volume:close()
  end }
end

--- Serves the snapshots of the volume that is mounted at `directory` as the service `name` until a signal comes ([`Service.run`]), and makes
--- one each day.
--- @entry a program that keeps the history of a disk
function Dump.run(name: string, directory: string, options?: Dump.Options): (true) | (nil, Failure)
  local dump: Dump.Open? = nil
  local days: Poll.Task? = nil
  return Service.run(name, function(): (Service.At) | (nil, Failure)
    local opened, why = Dump.open(directory, options)
    if opened == nil then return nil, why end
    dump = opened
    days = Poll.spawn(opened.daily)
    return opened.at
  end, function()
    if days ~= nil then days!:cancel() end
    if dump ~= nil then dump!.close() end
  end)
end

return Dump
