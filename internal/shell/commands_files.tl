--- Commands that make, move, describe and remove files.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Environment = require("internal.shell.environment")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Machine = require("internal.shell.machine")
local Mounts = require("internal.cosmic.mounts")
local Owners = require("internal.shell.owners")
local Rand = require("cosmic.rand")
local When = require("internal.shell.when")
local sys = require("cosmic.sys")

local type Command = Commands.Command
local type Options = Commands.Options

--- What a system call that answers a flag, words and a number did, as a failure. A program that serves files gives the words `why` and no number.
local function told(ok: boolean, errno?: integer, why?: string): (true) | (nil, Failure)
  if ok then return true end
  return nil, Failure.of_errno(errno or 0, why or "")
end

--- The name without the slashes at its end.
local function bare(name: string): string
  local text = name:gsub("/+$", "")
  return if text == "" and name ~= "" then "/" else text end
end

local function parent(name: string): string
  local dir = bare(name):match("^(.*)/[^/]*$")
  if dir == nil then return "." end
  return if dir == "" then "/" else bare(dir) end
end

local function same(a: sys.Stat, b: sys.Stat): boolean
  return a.dev == b.dev and a.ino == b.ino and a.ino ~= 0
end

--- The permission bits that `text` gives a file whose bits are `was`; nil where it is no mode.
local function mode_of(text: string, was: integer, dir: boolean): integer?
  if text:find("^[0-7]+$") ~= nil then
    local bits = (math.tointeger(tonumber(text, 8)) or 0) & 0xfff
    -- A directory stays one whose files take its group, unless five digits say otherwise.
    return if dir and #text <= 4 then bits | (was & 0xc00) else bits end
  end
  local mode = was & 0xfff
  for clause in (text .. ","):gmatch("([^,]*),") do
    local who, rest = clause:match("^([ugoa]*)([-+=].*)$")
    if who == nil or rest == nil then return nil end
    local mask = 0
    if who == "" then
      mask = ~Machine.umask() & 0x1ff
      who = "ugo"
    else
      mask = 0x1ff
    end
    if who:find("a", 1, true) ~= nil then who = "ugo" end
    while rest ~= "" do
      local op, letters, after = rest:match("^([-+=])([rwxXstugo]*)(.*)$")
      if op == nil or letters == nil or after == nil then return nil end
      local bits, special = 0, 0
      for letter in letters:gmatch(".") do
        if letter == "r" then
          bits = bits | 4
        elseif letter == "w" then
          bits = bits | 2
        elseif letter == "x" then
          bits = bits | 1
        elseif letter == "X" then
          if dir or (mode & 0x49) ~= 0 then bits = bits | 1 end
        elseif letter == "s" then
          if who:find("u", 1, true) ~= nil then special = special | 0x800 end
          if who:find("g", 1, true) ~= nil then special = special | 0x400 end
        elseif letter == "t" then
          special = special | 0x200
        elseif letter == "u" then
          bits = bits | ((mode >> 6) & 7)
        elseif letter == "g" then
          bits = bits | ((mode >> 3) & 7)
        else
          bits = bits | (mode & 7)
        end
      end
      local set, all = 0, 0
      for one in who:gmatch(".") do
        local shift = if one == "u" then 6 elseif one == "g" then 3 else 0 end
        set = set | (bits << shift)
        all = all | (7 << shift)
      end
      set = (set & mask) | special
      if op == "+" then
        mode = mode | set
      elseif op == "-" then
        mode = mode & ~set
      else
        mode = (mode & ~all) | set
      end
      rest = after
    end
  end
  return mode
end

--- How `ls -l` writes a mode.
local function mode_text(at: sys.Stat): string
  local kinds: {string: string} = { dir = "d", link = "l", fifo = "p", socket = "s", file = "-" }
  local kind = kinds[at.kind] or (if (at.mode & 0xf000) == 0x6000 then "b" else "c" end)
  local out: mut {string} = { kind }
  for i, shift in ipairs({ 6, 3, 0 }) do
    local bits = (at.mode >> shift) & 7
    local special = (at.mode & (0x1000 >> i)) ~= 0
    local on = if i == 3 then "t" else "s" end
    local run = if (bits & 1) ~= 0 then (if special then on else "x" end) else (if special then on:upper() else "-" end) end
    out[#out + 1] = (if (bits & 4) ~= 0 then "r" else "-" end) .. (if (bits & 2) ~= 0 then "w" else "-" end) .. run
  end
  return table.concat(out)
end

--- A size as `-h` shows it.
local function human(size: integer): string
  if size < 1024 then return tostring(size) end
  local value: number = size
  for unit in ("KMGTPE"):gmatch(".") do
    value = value / 1024
    if value < 1024 then
      -- It is never shown less than it is.
      if value < 9.95 then return string.format("%.1f%s", math.ceil(value * 10) / 10, unit) end
      return string.format("%d%s", math.ceil(value), unit)
    end
  end
  return tostring(size)
end

local record Shown
  --- What stands before the name.
  before: {string}
  name: string
  after: string
  color: string
end

local COLORS <const>: {string: string} = { dir = "\27[1;34m", link = "\27[1;36m", fifo = "\27[33m", socket = "\27[1;35m", program = "\27[1;32m" }

local record Listed
  name: string
  at: sys.Stat
end

local function ls(command: Command): integer
  local options = command:options("1alAdRhinsStrFpCxcuLHgk", { all = "a", ["almost-all"] = "A", directory = "d", recursive = "R", ["human-readable"] = "h", reverse = "r", color = "k", classify = "F" })
  local long = options:has("l") or options:has("n") or options:has("g")
  local width = command:columns()
  local columns = not long and not options:has("1") and (width ~= nil or options:has("C") or options:has("x"))
  local hidden = options:has("a") or options:has("A")
  local colored = width ~= nil and command.host:get("NO_COLOR") == nil
  local zone = When.zone(command.host:get("TZ"))
  local now = Clock.now_ns()

  local function stat(name: string, named: boolean): (sys.Stat) | (nil, string, integer)
    local follow = options:has("L") or (named and not long and not options:has("d") and not options:has("F")) or (named and options:has("H"))
    if follow then
      local found = command:stat(name)
      if found ~= nil then return found end
    end
    return command:look(name, true)
  end

  local function ordered(list: mut {Listed})
    local function time(at: sys.Stat): integer
      return When.of(at, if options:has("c") then "c" elseif options:has("u") then "a" else "m" end)
    end
    table.sort(list, function(a: Listed, b: Listed): boolean
      if options:has("S") and a.at.size ~= b.at.size then return a.at.size > b.at.size end
      if options:has("t") and time(a.at) ~= time(b.at) then return time(a.at) > time(b.at) end
      return a.name < b.name
    end)
    if options:has("r") then
      local was: mut {Listed} = {}
      while #list > 0 do was[#was + 1] = table.remove(list)! end
      for _, one in ipairs(was) do
        list[#list + 1] = one
      end
    end
  end

  local function shown(one: Listed, place: string): Shown
    local at = one.at
    local before: mut {string} = {}
    if options:has("i") then before[#before + 1] = tostring(at.ino) end
    if options:has("s") then before[#before + 1] = tostring((at.size + 1023) // 1024) end
    local name = one.name
    if width ~= nil then name = name:gsub("%c", "?") end
    local after = ""
    local color = COLORS[at.kind] or ""
    local program = at.kind == "file" and (at.mode & 0x49) ~= 0 and not Machine.in_page()
    if program then color = COLORS["program"] or "" end
    if options:has("F") or options:has("p") then
      if at.kind == "dir" then
        after = "/"
      elseif options:has("F") then
        after = if at.kind == "link" then "@" elseif at.kind == "fifo" then "|" elseif at.kind == "socket" then "=" elseif program then "*" else "" end
      end
    end
    if long then
      before[#before + 1] = mode_text(at)
      before[#before + 1] = tostring(at.nlink)
      if not options:has("g") then
        before[#before + 1] = if options:has("n") then tostring(at.uid) else Owners.user(at.uid) end
      end
      before[#before + 1] = if options:has("n") then tostring(at.gid) else Owners.group(at.gid) end
      before[#before + 1] = if options:has("h") then human(at.size) else tostring(at.size) end
      local seconds = if options:has("c") then at.ctime elseif options:has("u") then at.atime else at.mtime end
      local ns = seconds * 1000000000
      local near = math.abs(now - ns) < 15778476000000000
      before[#before + 1] = When.format(ns, if near then "%b %e %H:%M" else "%b %e  %Y" end, zone)
      if at.kind == "link" then
        local to, _ = Fs.readlink(command:path(command:join(place, one.name)))
        after = " -> " .. (to or "?")
      end
    end
    return { before = before, name = name, after = after, color = if colored then color else "" end }
  end

  local function printed(list: {Listed}, place: string)
    local rows: mut {Shown} = {}
    for _, one in ipairs(list) do
      local row = shown(one, place)
      rows[#rows + 1] = row
    end
    -- Each column is as wide as its widest; numbers stand to the right.
    local wide: mut {integer: integer} = {}
    local most = 0
    for _, row in ipairs(rows) do
      for i, text in ipairs(row.before) do
        wide[i] = math.max(wide[i] or 0, #text)
      end
      most = math.max(most, (utf8.len(row.name) or #row.name) + #row.after)
    end
    local function line(row: Shown): string
      local parts: mut {string} = {}
      for i, text in ipairs(row.before) do
        local gap = (" "):rep((wide[i] or 0) - #text)
        parts[#parts + 1] = (if text:find("^%d") ~= nil then gap .. text else text .. gap end) .. " "
      end
      parts[#parts + 1] = if row.color ~= "" then row.color .. row.name .. "\27[0m" else row.name end
      parts[#parts + 1] = row.after
      return table.concat(parts)
    end
    if not columns then
      for _, row in ipairs(rows) do
        command.out:write(line(row) .. "\n")
      end
      return
    end
    local before = 0
    for _, size in pairs(wide) do
      before = before + size + 1
    end
    local size = most + before + 2
    local across = math.max(1, ((width or 80) + 2) // size)
    local down = (#rows + across - 1) // across
    for r = 1, down do
      local parts: mut {string} = {}
      for c = 1, across do
        local at = if options:has("x") then (r - 1) * across + c else (c - 1) * down + r end
        local row = rows[at]
        if row ~= nil then
          local gap = size - before - (utf8.len(row.name) or #row.name) - #row.after
          local last = if options:has("x") then c == across or at == #rows else at + down > #rows end
          local text = line(row)
          parts[#parts + 1] = if last then text else text .. (" "):rep(gap) end
        end
      end
      command.out:write(table.concat(parts) .. "\n")
    end
  end

  local first = true
  local function listed(name: string, header: boolean)
    local names = command:names(name)
    if names == nil then return end
    if header then
      command.out:write((if first then "" else "\n" end) .. name .. ":\n")
    end
    first = false
    local list: mut {Listed} = {}
    if options:has("a") then
      for _, one in ipairs({ ".", ".." }) do
        local at, _, _ = stat(command:join(name, one), false)
        if at ~= nil then list[#list + 1] = { name = one, at = at } end
      end
    end
    local total = 0
    local paths: mut {string} = {}
    for _, one in ipairs(names) do
      if hidden or one:sub(1, 1) ~= "." then paths[#paths + 1] = command:join(name, one) end
    end
    local stats = command:stats(paths, not options:has("L"))
    for _, one in ipairs(names) do
      if hidden or one:sub(1, 1) ~= "." then
        local path = command:join(name, one)
        local at, why, errno: sys.Stat?, string?, integer? = stats[path], nil, nil
        -- With -L, a link that leads nowhere is shown as the link.
        if at == nil then
          at, why, errno = stat(path, false)
        end
        if at ~= nil then
          list[#list + 1] = { name = one, at = at }
          total = total + ((at.size + 4095) // 4096) * 4
        elseif errno ~= sys.ENOENT then
          -- A mount whose server does not answer, for one. A file can also have gone since.
          command:fail(path .. ": " .. (why or ""))
        end
      end
    end
    ordered(list)
    if long then command.out:write("total " .. tostring(total) .. "\n") end
    printed(list, name)
    Flow.breathe()
    if options:has("R") then
      for _, one in ipairs(list) do
        if one.at.kind == "dir" and one.name ~= "." and one.name ~= ".." then
          listed(command:join(name, one.name), true)
        end
      end
    end
  end

  local names = options.words
  if #names == 0 then names = { "." } end
  local files: mut {Listed} = {}
  local dirs: mut {Listed} = {}
  for _, name in ipairs(names) do
    local at, why = stat(name, true)
    if at == nil then
      command:fail(name .. ": " .. why)
    elseif at.kind == "dir" and not options:has("d") then
      dirs[#dirs + 1] = { name = name, at = at }
    else
      files[#files + 1] = { name = name, at = at }
    end
  end
  ordered(files)
  ordered(dirs)
  if #files > 0 then
    printed(files, "")
    first = false
  end
  for _, one in ipairs(dirs) do
    listed(one.name, #names > 1 or options:has("R"))
  end
  return command.status
end

--- Ends the name of the file with the marks and comments of another: those of `plan.md` are in `plan.md.marks.svg`. `cp` and `mv` take
--- that file along.
local MARKS <const> = ".marks.svg"

--- Returns the file with the marks of `from`, to go along to `to`. Returns nil if there is none, or if it is `to`.
local function marks_of(command: Command, from: string, to: string): string?
  local marks = bare(from) .. MARKS
  local at = command:stat(marks, true)
  local leads_to = command:behind(marks, at)
  if at == nil or leads_to == nil or leads_to.kind == "dir" then return nil end
  local target = command:stat(to, true)
  return if target ~= nil and same(target, at) then nil else marks end
end

--- Returns which of `froms` is the file `marks`, or nil.
local function named(command: Command, marks: string, froms: {string}): integer?
  local at = command:stat(marks, true)
  for i, one in ipairs(froms) do
    local other = if one:sub(-#MARKS) == MARKS then command:stat(one, true) else nil end
    if at ~= nil and other ~= nil and same(other, at) then return i end
  end
  return nil
end

--- How a copy is made.
local record Copying
  keeps: boolean
  links: boolean
  tree: boolean
  force: boolean
  asks: boolean
  never: boolean
  newer: boolean
  says: boolean
  --- "" for a copy, "l" for another name of the file, "s" for a link to it.
  instead: string
  --- Set if the last file was copied, and did not stay as it was by one of the options above.
  mut copied: boolean
end

--- Copies the bytes of a file.
local function copy_bytes(command: Command, from: string, to: string, mode: integer, force: boolean): (true) | (nil, Failure)
  local source, why = Fs.open_read(command:path(from))
  if source == nil then return nil, why end
  local input <close> = source
  local flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
  local path = command:path(to)
  local first, _, refused = sys.open(path, flags, mode & 0x1ff)
  local fd = first
  if fd == nil then
    if not force then return nil, Failure.system(refused!) end
    local _, _, _ = sys.unlink(path)
    local again, _, errno = sys.open(path, flags, mode & 0x1ff)
    if again == nil then return nil, Failure.system(errno) end
    fd = again
  end
  local output <close> = Fs.from_fd(fd)
  while true do
    local text, trouble = input:read(1048576)
    if text == nil then return nil, trouble end
    if text == false then return output:close() end
    local ok, full = output:write(text)
    if ok == nil then return nil, full end
    Flow.breathe()
  end
end

--- Gives `to` the time and the bits of `at`.
local function keep(command: Command, to: string, at: sys.Stat)
  local path = command:path(to)
  if at.kind == "link" then
    local _, _, _ = sys.lchown(path, at.uid, at.gid)
    return
  end
  local _, _, _ = sys.chown(path, at.uid, at.gid)
  local _, _, _ = sys.chmod(path, at.mode & 0xfff)
  local _, _, _ = sys.utimensat(path, at.atime, at.atime_ns, at.mtime, at.mtime_ns)
end

--- The directory above `path`, which is one, through links as the system goes.
local function parent_of(path: string): string
  local real, _ = sys.realpath(path)
  return parent(real or path)
end

local function copy(command: Command, from: string, to: string, how: Copying, within: {sys.Stat}): boolean
  Flow.breathe()
  how.copied = false
  local at, lost = command:look(from, how.links)
  if at == nil then
    command:fail(from .. ": " .. lost)
    return false
  end
  local entry = command:stat(to, true)
  local there = command:behind(to, entry)
  if there ~= nil and same(at, there) and how.instead == "" and at.kind ~= "link" then
    command:fail("`" .. from .. "` and `" .. to .. "` are the same file")
    return false
  end
  local source = command:behind(from, at)
  if entry ~= nil and source ~= nil and same(source, entry) and (how.instead ~= "" or at.kind == "link") then
    -- To put a link there would be to lose the only file.
    command:fail("`" .. from .. "` and `" .. to .. "` are the same file")
    return false
  end
  local ok, why: true?, Failure? = nil, nil
  if at.kind == "dir" then
    if not how.tree then
      command:fail("`" .. from .. "` is a directory; use -r to copy directories")
      return false
    end
    for _, one in ipairs(within) do
      if same(one, at) then
        command:fail("`" .. from .. "` leads back to a directory it is in")
        return false
      end
    end
    if #within == 0 then
      -- The nearest directory above the target that is there, and all above it.
      local above = command:path(to)
      while true do
        local one, _ = Fs.stat(above)
        if one ~= nil and same(one, at) then
          command:fail("cannot copy a directory into itself: `" .. to .. "`")
          return false
        end
        if above == "/" or above == "" or above == "." then break end
        above = if one ~= nil then parent_of(above) else parent(above) end
      end
    end
    local made = false
    if there == nil then
      ok, why = Fs.mkdirs(command:path(to))
      if not command:did(to, ok, why) then return false end
      made = true
      if how.says then command.out:write("'" .. from .. "' -> '" .. to .. "'\n") end
    elseif there.kind ~= "dir" then
      command:fail("`" .. to .. "` is not a directory")
      return false
    end
    local names = command:names(from)
    if names == nil then return false end
    local inner: mut {sys.Stat} = {}
    for _, one in ipairs(within) do
      inner[#inner + 1] = one
    end
    inner[#inner + 1] = at
    local all = true
    for _, name in ipairs(names) do
      if not copy(command, command:join(from, name), command:join(to, name), how, inner) then
        all = false
      end
    end
    if how.keeps then
      keep(command, to, at)
    elseif made then
      local _, _, _ = sys.chmod(command:path(to), at.mode & 0x1ff & ~Machine.umask())
    end
    return all
  end
  if there ~= nil then
    if there.kind == "dir" then
      command:fail("`" .. to .. "` is a directory")
      return false
    end
    if how.never then return true end
    if how.newer and (there.mtime > at.mtime or (there.mtime == at.mtime and there.mtime_ns >= at.mtime_ns)) then
      return true
    end
    if how.asks and not command:agreed("overwrite `" .. to .. "`?") then return true end
  end
  local path = command:path(to)
  if how.instead ~= "" or at.kind == "link" then
    if entry ~= nil then
      if not how.force and how.instead ~= "" then
        command:fail(to .. ": File exists")
        return false
      end
      local _, _, _ = sys.unlink(path)
    end
    if how.instead == "l" then
      local done, _, errno = sys.link(command:path(from), path)
      ok, why = told(done, errno)
    else
      local target: string? = from
      if at.kind == "link" and how.instead == "" then
        local read, _ = Fs.readlink(command:path(from))
        target = read
      end
      ok, why = Fs.symlink(target or "", path)
    end
  elseif at.kind == "fifo" then
    local done, _, errno = sys.mkfifo(path, at.mode & 0x1ff)
    ok, why = told(done, errno)
  elseif at.kind == "file" or not how.tree then
    ok, why = copy_bytes(command, from, to, at.mode, how.force)
  else
    command:fail(from .. ": a " .. at.kind .. " cannot be copied")
    return false
  end
  if not command:did(if ok == nil and command:stat(to) == nil and command:stat(parent(to)) ~= nil then from .. " to " .. to else to end, ok, why) then
    return false
  end
  if how.keeps then keep(command, to, at) end
  if how.says then command.out:write("'" .. from .. "' -> '" .. to .. "'\n") end
  how.copied = true
  return true
end

--- The sources and the target of `cp`, `mv`, `ln` and `install`, and whether the target is a directory to put them in.
local function targets(command: Command, options: Options): {string}, string, boolean
  local words: mut {string} = {}
  for _, word in ipairs(options.words) do
    words[#words + 1] = word
  end
  local dir = options.values["t"]
  if dir ~= nil then
    if #words == 0 then command:misused("name what to put in " .. dir) end
    return words, dir, true
  end
  local to = table.remove(words)
  if to == nil or #words == 0 then command:misused("name a source and a target") end
  local into = not options:has("T") and command:is_dir(to)
  if #words > 1 and not into then command:stop("`" .. to .. "` is not a directory") end
  return words, to, into
end

local function cp(command: Command): integer
  local options = command:options("rRapdfinuvTPLHlst:", { recursive = "r", archive = "a", force = "f", interactive = "i", ["no-clobber"] = "n", update = "u", verbose = "v", preserve = "p", link = "l", ["symbolic-link"] = "s", ["target-directory"] = "t", ["no-target-directory"] = "T", dereference = "L", ["no-dereference"] = "P" })
  local froms, to, into = targets(command, options)
  local tree = options:has("r") or options:has("R") or options:has("a")
  local how: Copying = {
    keeps = options:has("p") or options:has("a"), links = (tree or options:has("d") or options:has("P")) and not options:has("L"), tree = tree,
    force = options:has("f"), asks = options:has("i"), never = options:has("n"), newer = options:has("u"), says = options:has("v"),
    instead = if options:has("l") then "l" elseif options:has("s") then "s" else "" end, copied = false,
  }
  local along: Copying = { keeps = how.keeps, links = how.links, tree = how.tree, force = how.force, asks = false, never = false, newer = false, says = how.says, instead = "", copied = false }
  for _, from in ipairs(froms) do
    local target = if into then command:join(to, command:base(from)) else to end
    local marks = if how.instead == "" then marks_of(command, from, target) else nil end
    if marks ~= nil and named(command, marks, froms) ~= nil then marks = nil end
    if marks ~= nil then
      local there = command:stat(target)
      -- A device has no marks.
      if (there ~= nil and there.kind ~= "file" and there.kind ~= "dir") or Fs.in_place(command:path(target)) == true then
        marks = nil
      end
    end
    local done = copy(command, from, target, how, {})
    if not done or marks == nil then continue end
    if command:is_dir(from) then
      copy(command, marks, bare(target) .. MARKS, how, {})
    elseif how.copied then
      -- The options have decided about the file, so its marks are in no doubt.
      copy(command, marks, bare(target) .. MARKS, along, {})
    end
  end
  return command.status
end

--- Whether `a` was changed when `b` was or later.
local function not_older(a: sys.Stat, b: sys.Stat): boolean
  return a.mtime > b.mtime or (a.mtime == b.mtime and a.mtime_ns >= b.mtime_ns)
end

--- Makes room at `to`, where `there` is, for `at` from another file system, by the rules of `rename`.
local function make_room(command: Command, to: string, there: sys.Stat, at: sys.Stat): (true) | (nil, Failure)
  local path = command:path(to)
  if there.kind == "dir" and at.kind ~= "dir" then return nil, Failure.system(sys.EISDIR) end
  if there.kind ~= "dir" and at.kind == "dir" then return nil, Failure.system(sys.ENOTDIR) end
  local done, _, errno: boolean, string?, integer? = false, nil, nil
  if there.kind == "dir" then
    done, _, errno = sys.rmdir(path)
  else
    done, _, errno = sys.unlink(path)
  end
  return told(done, errno)
end

--- Returns whether `mv` moves `from` to `to`, by its options and the answer of the person.
local function moves(command: Command, from: string, to: string, options: Options): boolean
  local at, why = command:look(from, true)
  local there = command:stat(to, true)
  if at == nil then
    command:fail(from .. ": " .. why)
    return false
  end
  if there == nil then return true end
  if same(at, there) then
    command:fail("`" .. from .. "` and `" .. to .. "` are the same file")
    return false
  end
  if options:has("n") or (options:has("u") and not_older(there, at)) then return false end
  return not options:has("i") or command:agreed("overwrite `" .. to .. "`?")
end

--- Returns what `errno` of a rename says. As in [`told`], `why` counts where it is 0.
local function unmoved(errno: integer?, why: string?): string
  if errno == 0 and why ~= nil then return why end
  return if errno == sys.EINVAL then "cannot move a directory into itself" else sys.errno_message(errno or 0) end
end

--- Moves `from` to `to`. It returns whether it did.
local function move(command: Command, from: string, to: string): boolean
  local done, why, errno = sys.rename(command:path(from), command:path(to))
  if done then return true end
  if errno ~= sys.EXDEV then
    command:fail(from .. " to " .. to .. ": " .. unmoved(errno, why))
    return false
  end
  -- Another file system takes a copy.
  local how: Copying = { keeps = true, links = true, tree = true, force = true, asks = false, never = false, newer = false, says = false, instead = "", copied = false }
  local at, there = command:stat(from, true), command:stat(to, true)
  local room, full: true?, Failure? = true, nil
  if at ~= nil and there ~= nil then room, full = make_room(command, to, there, at) end
  if not command:did(to, room, full) or not copy(command, from, to, how, {}) then return false end
  local gone, unremoved = Fs.remove_tree(command:path(from))
  return command:did(from, gone, unremoved)
end

local function mv(command: Command): integer
  local options = command:options("finuvTt:", { force = "f", interactive = "i", ["no-clobber"] = "n", update = "u", verbose = "v", ["target-directory"] = "t", ["no-target-directory"] = "T" })
  local froms, target, into = targets(command, options)
  local function said(from: string, to: string)
    if options:has("v") then command.out:write("'" .. from .. "' -> '" .. to .. "'\n") end
  end
  -- The sources that went along with another.
  local gone: mut {integer: boolean} = {}
  for i, from in ipairs(froms) do
    if gone[i] == true then continue end
    local to = if into then command:join(target, command:base(from)) else target end
    if not moves(command, from, to, options) then continue end
    local marks, marks_to = marks_of(command, from, to), bare(to) .. MARKS
    local which = if marks ~= nil then named(command, marks, froms) else nil end
    if which ~= nil then
      if options:has("n") or options:has("u") or options:has("i") then
        -- These options are also about a file that the person names.
        marks = nil
      else
        gone[which] = true
      end
    end
    local mounted = Mounts.now
    if marks ~= nil and mounted ~= nil then
      -- A volume gives both their new names in one change, or moves neither.
      local both, why, errno = mounted.rename_both(command:path(from), command:path(to), command:path(marks), command:path(marks_to))
      if both then
        said(from, to)
        said(marks, marks_to)
        continue
      end
      if errno ~= sys.EXDEV then
        command:fail(from .. " and " .. marks .. " to " .. to .. ": " .. unmoved(errno, why))
        continue
      end
    end
    if not move(command, from, to) then continue end
    said(from, to)
    if marks ~= nil and move(command, marks, marks_to) then said(marks, marks_to) end
  end
  return command.status
end

local function rm(command: Command): integer
  local options = command:options("rRfivdI", { recursive = "r", force = "f", interactive = "i", verbose = "v", dir = "d" })
  local tree = options:has("r") or options:has("R")
  local forced, asks = false, false
  for _, letter in ipairs(options.order) do
    if letter == "f" then
      forced, asks = true, false
    elseif letter == "i" then
      forced, asks = false, true
    end
  end
  if #options.words == 0 and not forced then command:misused("name what to remove") end
  local function said(name: string)
    if options:has("v") then command.out:write("removed '" .. name .. "'\n") end
  end
  local function remove(name: string, at: sys.Stat)
    local path = command:path(name)
    if at.kind ~= "dir" then
      if asks and not command:agreed("remove `" .. name .. "`?") then return end
      local done, words, errno = sys.unlink(path)
      local ok, why = told(done, errno, words)
      if command:did(name, ok, why) then said(name) end
      return
    end
    if tree and not asks and not options:has("v") then
      local ok, why = Fs.remove_tree(path)
      command:did(name, ok, why)
      return
    end
    if tree then
      if asks and not command:agreed("go into `" .. name .. "`?") then return end
      for _, one in ipairs(command:names(name) or {}) do
        local inner = command:stat(command:join(name, one), true)
        if inner ~= nil then remove(command:join(name, one), inner) end
      end
      if asks and not command:agreed("remove the directory `" .. name .. "`?") then return end
    end
    local done, words, errno = sys.rmdir(path)
    local ok, why = told(done, errno, words)
    if command:did(name, ok, why) then said(name) end
  end
  for _, name in ipairs(options.words) do
    local last = name:match("([^/]*)/*$")
    local path = command:path(name)
    if last == "." or last == ".." then
      command:fail("cannot remove `.` or `..`: " .. name)
    elseif path:find("^/+$") ~= nil then
      command:fail("cannot remove `/`")
    else
      local at, why = command:look(name, true)
      if at == nil then
        if not forced then command:fail(name .. ": " .. why) end
      elseif at.kind == "dir" and not tree and not options:has("d") then
        command:fail("`" .. name .. "` is a directory; use -r to remove directories")
      else
        remove(bare(name), at)
      end
    end
    Flow.breathe()
  end
  return command.status
end

local function mkdir(command: Command): integer
  local options = command:options("pvm:", { parents = "p", verbose = "v", mode = "m" })
  if #options.words == 0 then command:misused("name a directory") end
  local text = options.values["m"]
  local mode = if text ~= nil then mode_of(text, 0x1ff, true) else nil end
  if text ~= nil and mode == nil then command:stop("`" .. text .. "` is not a valid mode") end
  for _, name in ipairs(options.words) do
    local path = command:path(name)
    local ok, why: true?, Failure? = nil, nil
    local there = command:is_dir(name)
    if options:has("p") then
      ok, why = Fs.mkdirs(path)
    else
      local done, words, errno = sys.mkdir(path)
      ok, why = told(done, errno, words)
    end
    if command:did(name, ok, why) and not there then
      if mode ~= nil then
        ok, why = Fs.chmod(path, mode)
        command:did(name, ok, why)
      end
      if options:has("v") then command.out:write("made '" .. name .. "'\n") end
    end
  end
  return command.status
end

local function rmdir(command: Command): integer
  local options = command:options("pv", { parents = "p", ["ignore-fail-on-non-empty"] = "v" })
  if #options.words == 0 then command:misused("name a directory") end
  for _, word in ipairs(options.words) do
    local name = bare(word)
    while true do
      local done, words, errno = sys.rmdir(command:path(name))
      local ok, why = told(done, errno, words)
      if not command:did(name, ok, why) or not options:has("p") or name:find("/", 1, true) == nil or parent(name) == "/" then
        break
      end
      name = parent(name)
    end
  end
  return command.status
end

local function touch(command: Command): integer
  local options = command:options("cahmd:r:t:", { ["no-create"] = "c", date = "d", reference = "r", ["no-dereference"] = "h" })
  if #options.words == 0 then command:misused("name a file") end
  local at = Clock.now_ns()
  local text = options.values["d"]
  local stamp = options.values["t"]
  if stamp ~= nil then
    -- [[CC]YY]MMDDhhmm[.ss]
    local head, rest, second = stamp:match("^(%d*)(%d%d%d%d%d%d%d%d)%.?(%d*)$")
    if head == nil or rest == nil or (#head ~= 0 and #head ~= 2 and #head ~= 4) then
      command:misused("`" .. stamp .. "` is not a valid time for -t; write [[CC]YY]MMDDhhmm[.ss]")
    end
    local year = head
    if #head == 2 then year = (if head >= "69" then "19" else "20" end) .. head end
    if #head == 0 then
      year = When.format(Clock.now_ns(), "%Y", When.zone(command.host:get("TZ")))
    end
    text = (year .. "-" .. rest):gsub("(%d%d)(%d%d)(%d%d)(%d%d)$", "%1-%2 %3:%4") .. (if second ~= nil and second ~= "" then ":" .. second else "" end)
  end
  local like = options.values["r"]
  if text ~= nil then
    local parsed, why = When.parse(text, When.zone(command.host:get("TZ")))
    if parsed == nil then command:stop(why.message) end
    at = parsed
  end
  local atime, mtime = at, at
  if like ~= nil then
    local found, why = command:look(like)
    if found == nil then command:stop(like .. ": " .. why) end
    atime, mtime = When.of(found, "a"), When.of(found, "m")
  end
  local all = options:has("a") == options:has("m")
  for _, name in ipairs(options.words) do
    local path = command:path(name)
    -- With -h it is the link that is touched, and it is never made.
    local link = if options:has("h") then command:stat(name, true) else nil end
    if link ~= nil and link.kind == "link" then
      command:fail(name .. ": cannot set timestamps on a link on this system")
      continue
    end
    if command:stat(name) == nil then
      if options:has("c") then continue end
      local fd, _, errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT, 0x1b6)
      if fd == nil then
        command:fail(name .. ": " .. sys.errno_message(errno))
        continue
      end
      local _, _, _ = sys.close(fd)
    end
    local change, read = all or options:has("m"), all or options:has("a")
    local done, _, errno = sys.utimensat(path, if read then atime // 1000000000 else nil end, if read then atime % 1000000000 else nil end,
      if change then mtime // 1000000000 else nil end, if change then mtime % 1000000000 else nil end)
    local ok, why = told(done, errno)
    command:did(name, ok, why)
  end
  return command.status
end

local function ln(command: Command): integer
  local options = command:options("sfnviTrt:", { symbolic = "s", force = "f", ["no-dereference"] = "n", verbose = "v", ["target-directory"] = "t", ["no-target-directory"] = "T", relative = "r" })
  if Machine.in_wasm() and not options:has("s") then
    command:stop("this system does not support hard links; use `ln -s` for a symbolic link")
  end
  local words = options.words
  local froms, target, into: {string}, string, boolean
  if #words == 1 and options.values["t"] == nil then
    froms, target, into = words, ".", true
  else
    froms, target, into = targets(command, options)
    local there = command:stat(target, true)
    if options:has("n") and there ~= nil and there.kind == "link" then into = false end
  end
  for _, from in ipairs(froms) do
    local to = if into then command:join(target, command:base(from)) else target end
    local path = command:path(to)
    local there, source = command:stat(to, true), command:stat(from)
    if there ~= nil then
      if source ~= nil and same(there, source) then
        command:fail("`" .. from .. "` and `" .. to .. "` are the same file")
        continue
      end
      if options:has("f") or (options:has("i") and command:agreed("replace `" .. to .. "`?")) then
        local _, _, _ = sys.unlink(path)
      end
    end
    local text = from
    if options:has("r") then
      local near, _ = Fs.relative(command:path(from), command:path(parent(to)))
      text = near or from
    end
    local ok, why: true?, Failure? = nil, nil
    if options:has("s") then
      ok, why = Fs.symlink(text, path)
    else
      local done, _, errno = sys.link(command:path(from), path)
      ok, why = told(done, errno)
    end
    if command:did(to, ok, why) and options:has("v") then
      command.out:write("'" .. to .. "' -> '" .. text .. "'\n")
    end
  end
  return command.status
end

--- Does `each` to every file at and under `name`, a directory after what is in it.
local function under(command: Command, name: string, each: function(string, sys.Stat))
  local at, why = command:look(name, true)
  if at == nil then
    command:fail(name .. ": " .. why)
    return
  end
  if at.kind == "dir" then
    for _, one in ipairs(command:names(name) or {}) do
      under(command, command:join(name, one), each)
    end
  end
  Flow.breathe()
  each(name, at)
end

local function chmod(command: Command): integer
  local args: mut {string} = {}
  local tree, says = false, false
  for i, word in ipairs(command.args) do
    -- A mode may begin with `-`, as `-w` does.
    if word == "--" then
      for _, rest in ipairs(Commands.after(command.args, i)) do
        args[#args + 1] = rest
      end
      break
    elseif word == "-R" or word == "--recursive" then
      tree = true
    elseif word == "-v" or word == "-c" or word == "-f" then
      says = word ~= "-f"
    else
      args[#args + 1] = word
    end
  end
  local text = table.remove(args, 1)
  if text == nil or #args == 0 then command:misused("name a mode and a file") end
  local function change(name: string, at: sys.Stat)
    if at.kind == "link" then return end
    local mode = mode_of(text, at.mode, at.kind == "dir")
    if mode == nil then
      command:stop("`" .. text .. "` is not a valid mode; write 755, u+x or go-w")
    end
    local ok, why = Fs.chmod(command:path(name), mode)
    if command:did(name, ok, why) and says and mode ~= (at.mode & 0xfff) then
      command.out:write(string.format("mode of '%s' changed to %04o\n", name, mode))
    end
  end
  for _, name in ipairs(args) do
    local at, why = command:look(name)
    if at == nil then
      command:fail(name .. ": " .. why)
    elseif tree then
      under(command, name, change)
    else
      change(name, at)
    end
  end
  return command.status
end

local function owner(only_group: boolean): function(Command): integer
  return function(command: Command): integer
    local options = command:options("Rhvcf", { recursive = "R", ["no-dereference"] = "h" })
    local words: mut {string} = Commands.after(options.words, 0)
    local text = table.remove(words, 1)
    if text == nil or #words == 0 then command:misused("name an owner and a file") end
    local user, group = text, ""
    if only_group then
      user, group = "", text
    else
      local u, g = text:match("^([^:.]*)[:.](.*)$")
      if u ~= nil and g ~= nil then user, group = u, g end
    end
    local uid = if user == "" then -1 else Owners.uid(user) end
    local gid = if group == "" then -1 else Owners.gid(group) end
    if uid == nil then command:stop("no user `" .. user .. "`") end
    if gid == nil then command:stop("no group `" .. group .. "`") end
    local function change(name: string, at: sys.Stat)
      local path = command:path(name)
      local ok, why: true?, Failure? = nil, nil
      if at.kind == "link" and (options:has("h") or options:has("R")) then
        local done, _, errno = sys.lchown(path, uid, gid)
        ok, why = told(done, errno)
      else
        local done, _, errno = sys.chown(path, uid, gid)
        ok, why = told(done, errno)
      end
      command:did(name, ok, why)
    end
    for _, name in ipairs(words) do
      local at, why = command:look(name, true)
      if at == nil then
        command:fail(name .. ": " .. why)
      elseif options:has("R") then
        under(command, name, change)
      else
        change(name, at)
      end
    end
    return command.status
  end
end

local function stat(command: Command): integer
  local options = command:options("c:Lt", { format = "c", dereference = "L", terse = "t" })
  if #options.words == 0 then command:misused("name a file") end
  local format = options.values["c"]
  local zone = When.zone(command.host:get("TZ"))
  local kinds: {string: string} = { file = "regular file", dir = "directory", link = "symbolic link", fifo = "fifo", socket = "socket" }
  local function time(seconds: integer, ns: integer): string
    return When.format(seconds * 1000000000 + ns, "%Y-%m-%d %H:%M:%S.%N %z", zone)
  end
  for _, name in ipairs(options.words) do
    local at, why = command:look(name, not options:has("L"))
    if at == nil then
      command:fail(name .. ": " .. why)
    else
      local shown = name
      if at.kind == "link" then
        local to, _ = Fs.readlink(command:path(name))
        shown = "'" .. name .. "' -> '" .. (to or "?") .. "'"
      end
      local kind = kinds[at.kind] or (if (at.mode & 0xf000) == 0x6000 then "block special file" else "character special file" end)
      if at.kind == "file" and at.size == 0 then kind = "regular empty file" end
      local values: {string: string} = {
        n = name, N = if at.kind == "link" then shown else "'" .. name .. "'" end, s = tostring(at.size), b = tostring((at.size + 511) // 512), B = "512", f = string.format("%x", at.mode),
        a = string.format("%o", at.mode & 0xfff), A = mode_text(at), F = kind, u = tostring(at.uid), g = tostring(at.gid),
        U = Owners.user(at.uid), G = Owners.group(at.gid), i = tostring(at.ino), h = tostring(at.nlink), d = tostring(at.dev),
        X = tostring(at.atime), Y = tostring(at.mtime), Z = tostring(at.ctime), x = time(at.atime, at.atime_ns), y = time(at.mtime, at.mtime_ns),
        z = time(at.ctime, at.ctime_ns), o = "4096", ["%"] = "%",
      }
      local wanted = format or (if options:has("t") then "%n %s %b %f %u %g %d %i %h %X %Y %Z %o" else
        "  File: " .. shown:gsub("%%", "%%%%") .. "\n  Size: %s\tBlocks: %b\tIO Block: %o\t%F\nDevice: %d\tInode: %i\tLinks: %h\nAccess: (0%a/%A)  Uid: (%u/%U)   Gid: (%g/%G)\n" ..
          "Access: %x\nModify: %y\nChange: %z" end)
      command.out:write((wanted:gsub("%%(.)", values)) .. "\n")
    end
  end
  return command.status
end

local function mktemp(command: Command): integer
  local options = command:options("dqup:t\1:", { directory = "d", ["dry-run"] = "u", quiet = "q", tmpdir = "p", suffix = "\1" })
  local host = command.host
  local template = options.words[1]
  local dir = options.values["p"] or (if options:has("t") or template == nil then host:get("TMPDIR") or "/tmp" else nil end)
  local name = (template or "tmp.XXXXXX") .. (options.values["\1"] or "")
  local head, marks, tail = name:match("^(.-)(XXX+)([^X/]*)$")
  if head == nil or marks == nil or tail == nil then
    command:stop("`" .. name .. "` needs XXXXXX in its last part")
  end
  for _ = 1, 100 do
    local letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    local made = Rand.entropy(#marks)!:gsub(".", function(ch: string): string
      local at = (ch:byte() or 0) % #letters + 1
      return letters:sub(at, at)
    end)
    local file = head .. made .. tail
    if dir ~= nil then file = command:join(dir, file) end
    local path = command:path(file)
    local ok, why: true?, Failure? = nil, nil
    if options:has("u") then
      ok = if command:stat(file, true) == nil then true else nil end
    elseif options:has("d") then
      local done, _, errno = sys.mkdir(path, 0x1c0)
      ok, why = told(done, errno)
    else
      local fd, _, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
      if fd ~= nil then
        ok = true
        local _, _, _ = sys.close(fd)
      else
        why = Failure.system(errno)
      end
    end
    if ok ~= nil then
      command.out:write(file .. "\n")
      return 0
    end
    if why ~= nil and why.errno ~= sys.EEXIST then command:stop(file .. ": " .. why.message) end
  end
  command:stop("every name made from " .. name .. " is taken")
end

--- The path of `name` with no link in it; nil where a part of it is missing, but for the last where `last` is false.
local function resolved(command: Command, name: string, last: boolean, links?: integer): string?
  local path, _ = sys.realpath(command:path(name))
  if path ~= nil then return Environment.shown(path) end
  if last then return nil end
  -- A link to nothing leads to where that would be.
  local to, _ = Fs.readlink(command:path(name))
  if to ~= nil then
    if (links or 0) >= 40 then return nil end
    return resolved(command, if to:sub(1, 1) == "/" then to else command:join(parent(name), to) end, last, (links or 0) + 1)
  end
  local dir, _ = sys.realpath(command:path(parent(name)))
  if dir == nil then return nil end
  return command:join(Environment.shown(dir), command:base(name))
end

local function realpath(command: Command): integer
  local options = command:options("eqmsz", { ["canonicalize-existing"] = "e", quiet = "q", ["canonicalize-missing"] = "m", strip = "s" })
  if #options.words == 0 then command:misused("name a path") end
  for _, name in ipairs(options.words) do
    local path = resolved(command, name, options:has("e"))
    if path == nil and options:has("m") then path = Environment.shown(command:path(name)) end
    if path ~= nil then
      command.out:write(path .. "\n")
    elseif options:has("q") then
      command.status = 1
    else
      command:fail(name .. ": No such file or directory")
    end
  end
  return command.status
end

local function readlink(command: Command): integer
  local options = command:options("fnqem", { canonicalize = "f", ["no-newline"] = "n" })
  if #options.words == 0 then command:misused("name a link") end
  for _, name in ipairs(options.words) do
    local text: string? = nil
    if options:has("f") or options:has("e") or options:has("m") then
      text = resolved(command, name, options:has("e"))
    else
      local read, _ = Fs.readlink(command:path(name))
      text = read
    end
    if text == nil then
      command.status = 1
    else
      command.out:write(text .. (if options:has("n") then "" else "\n" end))
    end
  end
  return command.status
end

local function truncate(command: Command): integer
  local options = command:options("cs:", { size = "s", ["no-create"] = "c" })
  local text = options.values["s"]
  if text == nil or #options.words == 0 then command:misused("give -s SIZE and a file") end
  local sign, digits = text:match("^([-+<>]?)(.*)$")
  local size = command:size(digits or "")
  for _, name in ipairs(options.words) do
    local at = command:stat(name)
    if at == nil and options:has("c") then continue end
    local was = if at ~= nil then at.size else 0 end
    local new = if sign == "+" then was + size elseif sign == "-" then math.max(0, was - size) elseif sign == "<" then math.min(was, size) elseif sign == ">" then math.max(was, size) else size end
    local fd, _, errno = sys.open(command:path(name), sys.O_WRONLY | sys.O_CREAT, 0x1b6)
    if fd == nil then
      command:fail(name .. ": " .. sys.errno_message(errno))
    else
      local done, _, refused = sys.ftruncate(fd, new)
      local ok, why = told(done, refused)
      local _, _, _ = sys.close(fd)
      command:did(name, ok, why)
    end
  end
  return command.status
end

local function install(command: Command): integer
  local options = command:options("dDm:o:g:t:Tvpcs", { directory = "d", mode = "m", owner = "o", group = "g", ["target-directory"] = "t" })
  local text = options.values["m"] or "755"
  local mode = mode_of(text, 0, options:has("d"))
  if mode == nil then command:stop("`" .. text .. "` is not a valid mode") end
  local function finish(name: string)
    local ok, why = Fs.chmod(command:path(name), mode)
    command:did(name, ok, why)
    local user, group = options.values["o"], options.values["g"]
    if user ~= nil or group ~= nil then
      local uid = if user ~= nil then Owners.uid(user) else -1 end
      local gid = if group ~= nil then Owners.gid(group) else -1 end
      if uid == nil or gid == nil then command:stop("no such user or group") end
      local done, _, errno = sys.chown(command:path(name), uid, gid)
      ok, why = told(done, errno)
      command:did(name, ok, why)
    end
  end
  if options:has("d") then
    for _, name in ipairs(options.words) do
      local ok, why = Fs.mkdirs(command:path(name))
      if command:did(name, ok, why) then finish(name) end
    end
    return command.status
  end
  if options:has("D") then
    local last = options.words[#options.words]
    local dir = options.values["t"] or (if last ~= nil then parent(last) else "." end)
    local ok, why = Fs.mkdirs(command:path(dir))
    command:did(dir, ok, why)
  end
  local froms, target, into = targets(command, options)
  local how: Copying = { keeps = options:has("p"), links = false, tree = false, force = true, asks = false, never = false, newer = false, says = options:has("v"), instead = "", copied = false }
  for _, from in ipairs(froms) do
    local to = if into then command:join(target, command:base(from)) else target end
    local at, there = command:stat(from), command:stat(to, true)
    -- What cannot be copied takes nothing's place.
    if at ~= nil and at.kind == "file" and there ~= nil and there.kind ~= "dir" then
      if same(at, there) then
        command:fail("`" .. from .. "` and `" .. to .. "` are the same file")
        continue
      end
      local readable, _, errno = sys.access(command:path(from), sys.R_OK)
      if not readable then
        command:fail(from .. ": " .. sys.errno_message(errno))
        continue
      end
      local _, _, _ = sys.unlink(command:path(to))
    end
    if copy(command, from, to, how, {}) then finish(to) end
  end
  return command.status
end

local function du(command: Command): integer
  local options = command:options("sahkmbcd:x", { summarize = "s", all = "a", ["human-readable"] = "h", bytes = "b", total = "c", ["max-depth"] = "d" })
  local most = if options:has("s") then 0 else command:count(options, "d", math.maxinteger) end
  local seen: mut {string: boolean} = {}
  local function shown(size: integer): string
    if options:has("h") then return human(size) end
    if options:has("b") then return tostring(size) end
    local unit = if options:has("m") then 1048576 else 1024 end
    return tostring((size + unit - 1) // unit)
  end
  local function measure(name: string, depth: integer, known?: sys.Stat): integer
    local at, why: sys.Stat?, string? = known, nil
    if at == nil then
      at, why = command:look(name, true)
    end
    if at == nil then
      command:fail(name .. ": " .. (why or ""))
      return 0
    end
    if at.nlink > 1 and at.kind ~= "dir" then
      local key = tostring(at.dev) .. ":" .. tostring(at.ino)
      if seen[key] == true then return 0 end
      seen[key] = true
    end
    Flow.breathe()
    local size = if options:has("b") then at.size elseif at.kind == "file" then ((at.size + 4095) // 4096) * 4096 elseif at.kind == "dir" then 4096 else 0 end
    if at.kind == "dir" then
      local names = command:names(name) or {}
      local ahead = command:ahead(name, names, true)
      for i, one in ipairs(names) do
        size = size + measure(command:join(name, one), depth + 1, ahead(i))
      end
    end
    if depth <= most and (at.kind == "dir" or depth == 0 or options:has("a")) then
      command.out:write(shown(size) .. "\t" .. name .. "\n")
    end
    return size
  end
  local names = options.words
  if #names == 0 then names = { "." } end
  local total = 0
  for _, name in ipairs(names) do
    total = total + measure(name, 0)
  end
  if options:has("c") then command.out:write(shown(total) .. "\ttotal\n") end
  return command.status
end

local function tree(command: Command): integer
  local options = command:options("adL:")
  local most = command:count(options, "L", math.maxinteger)
  local dirs, files = 0, 0
  local function walk(name: string, before: string, depth: integer)
    local names: mut {string} = {}
    for _, one in ipairs(command:names(name) or {}) do
      if (options:has("a") or one:sub(1, 1) ~= ".") and (not options:has("d") or command:is_dir(command:join(name, one))) then
        names[#names + 1] = one
      end
    end
    local ahead = command:ahead(name, names, true)
    for i, one in ipairs(names) do
      local last = i == #names
      local path = command:join(name, one)
      local at = ahead(i) or command:stat(path, true)
      local more = ""
      if at ~= nil and at.kind == "link" then
        local to, _ = Fs.readlink(command:path(path))
        more = " -> " .. (to or "?")
      end
      command.out:write(before .. (if last then "└── " else "├── " end) .. one .. more .. "\n")
      Flow.breathe()
      if at ~= nil and at.kind == "dir" then
        dirs = dirs + 1
        if depth < most then
          walk(path, before .. (if last then "    " else "│   " end), depth + 1)
        end
      else
        files = files + 1
      end
    end
  end
  local names = options.words
  if #names == 0 then names = { "." } end
  for _, name in ipairs(names) do
    command.out:write(name .. "\n")
    walk(name, "", 1)
  end
  command.out:write("\n" .. tostring(dirs) .. (if dirs == 1 then " directory" else " directories" end) ..
      (if options:has("d") then "" else ", " .. tostring(files) .. (if files == 1 then " file" else " files" end) end) .. "\n")
  return command.status
end

local Files: Commands.Applets = {
  ls = { usage = "[-1aAdFhilnrRsStuxC] [FILE]...", about = "list files", run = ls },
  cp = { usage = "[-apRrfinuvlsLPT] FILE... TARGET", about = "copy files, each with its FILE.marks.svg but for -l and -s; -r copies directories", run = cp },
  mv = { usage = "[-finuvT] FILE... TARGET", about = "move or rename files, each with its FILE.marks.svg", run = mv },
  rm = { usage = "[-rfivd] FILE...", about = "remove files; -r removes directories", run = rm },
  mkdir = { usage = "[-pv] [-m MODE] DIR...", about = "make directories; -p makes parent directories too", run = mkdir },
  rmdir = { usage = "[-p] DIR...", about = "remove empty directories", run = rmdir },
  touch = { usage = "[-cam] [-d TIME] [-r FILE] FILE...", about = "make files, or set their times", run = touch },
  ln = { usage = "[-sfnvrT] TARGET... NAME", about = "make links; -s makes symbolic ones", run = ln },
  chmod = { usage = "[-R] MODE FILE...", about = "change permissions: 755, u+x", run = chmod },
  chown = { usage = "[-Rh] USER[:GROUP] FILE...", about = "change owners", run = owner(false) },
  chgrp = { usage = "[-Rh] GROUP FILE...", about = "change groups", run = owner(true) },
  stat = { usage = "[-Lt] [-c FORMAT] FILE...", about = "describe files", run = stat },
  mktemp = { usage = "[-dqu] [-p DIR] [TEMPLATE]", about = "make a file or directory with a unique name", run = mktemp },
  basename = { usage = "PATH [SUFFIX]", about = "print the last part of a path", run = function(command: Command): integer
    local options = command:options("as:")
    local suffix = options.values["s"]
    local words = options.words
    if #words == 0 then command:misused("name a path") end
    if suffix == nil and not options:has("a") then
      suffix = words[2]
      words = { Array.at(words, 1) }
    end
    for _, name in ipairs(words) do
      local text = command:base(name)
      if suffix ~= nil and suffix ~= "" and text ~= suffix and text:sub(-#suffix) == suffix then
        text = text:sub(1, #text - #suffix)
      end
      command.out:write(text .. "\n")
    end
    return 0
  end },
  dirname = { usage = "PATH...", about = "print a path without its last part", run = function(command: Command): integer
    local words = command:options("").words
    if #words == 0 then command:misused("name a path") end
    for _, name in ipairs(words) do
      command.out:write((if bare(name) == "/" then "/" else parent(name) end) .. "\n")
    end
    return 0
  end },
  realpath = { usage = "[-em] PATH...", about = "print a path with all links resolved", run = realpath },
  readlink = { usage = "[-fn] LINK...", about = "print what a link points to", run = readlink },
  truncate = { usage = "[-c] -s SIZE FILE...", about = "set the size of files", run = truncate },
  install = { usage = "[-dDpv] [-m MODE] [-t DIR] FILE... TARGET", about = "copy files and set their mode", run = install },
  du = { usage = "[-sahkmbc] [-d DEPTH] [FILE]...", about = "show disk space used by files", run = du },
  tree = { usage = "[-ad] [-L DEPTH] [DIR]...", about = "show directories as a tree", run = tree },
  mkfifo = { usage = "NAME...", about = "make named pipes", run = function(command: Command): integer
    for _, name in ipairs(command:options("").words) do
      local done, _, errno = sys.mkfifo(command:path(name), 0x1b6)
      local ok, why = told(done, errno)
      command:did(name, ok, why)
    end
    return command.status
  end },
  unlink = { usage = "FILE", about = "remove one name", run = function(command: Command): integer
    local name = command:options("").words[1]
    if name == nil then command:misused("name a file") end
    local done, _, errno = sys.unlink(command:path(name))
    local ok, why = told(done, errno)
    command:did(name, ok, why)
    return command.status
  end },
}

return Files
