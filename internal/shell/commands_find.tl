--- `find`.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Owners = require("internal.cosmic.owners")
local Pattern = require("internal.shell.pattern")
local Syntax = require("internal.shell.syntax")
local When = require("internal.shell.when")
local sys = require("cosmic.sys")

local type Command = Commands.Command

--- A file that the walk is at.
local record Visit
  path: string
  name: string
  --- The directory it was found from, as it was named.
  start: string
  at: sys.Stat
  depth: integer
  --- Set by `-prune`.
  mut pruned: boolean
end

local type Test = function(Visit): boolean

local class Reader
  command: Command
  words: {string}
  mut at: integer
  mut least: integer
  mut most: integer
  mut inner_first: boolean
  --- Whether something of it prints or acts, so that it does not print by itself.
  mut acts: boolean
  --- Whether it runs commands, which can change the files that come next.
  mut runs: boolean
  --- What the end of the walk runs.
  mut last: mut {function()}
  mut done: boolean
  --- Whether it stays on the file system it began on, and whether it goes through links.
  mut one_device: boolean
  mut follow: boolean

  function next_word(self, name: string): string
    self.at = self.at + 1
    local word = self.words[self.at - 1]
    if word == nil then self.command:stop(name .. " needs a word after it") end
    return word
  end

  --- `+5`, `-5` or `5` as a test of a number, which `each` units are one of, rounded up where `up`.
  function number(self, name: string, text: string): function(integer): boolean
    local sign, digits = text:match("^([-+]?)(%d+)$")
    local n = math.tointeger(tonumber(digits or ""))
    if n == nil then self.command:stop(name .. ": `" .. text .. "` is not a number") end
    if sign == "+" then return function(value: integer): boolean return value > n end end
    if sign == "-" then return function(value: integer): boolean return value < n end end
    return function(value: integer): boolean return value == n end
  end

  function glob(self, word: string, whole: boolean, any_case: boolean): Test
    local glob = if any_case then word:lower() else word end
    return function(visit: Visit): boolean
      local text = if whole then visit.path else visit.name end
      return Pattern.matches(glob, if any_case then text:lower() else text end)
    end
  end

  function age(self, name: string, field: "a" | "c" | "m", unit: integer): Test
    local holds = self:number(name, self:next_word(name))
    local now = Clock.now_ns() // 1000000000
    return function(visit: Visit): boolean
      local time = if field == "a" then visit.at.atime elseif field == "c" then visit.at.ctime else visit.at.mtime end
      return holds((now - time) // unit)
    end
  end

  function newer(self, name: string): Test
    local word = self:next_word(name)
    local time = 0
    if name == "-newermt" then
      local ns, why = When.parse(word, When.zone(self.command.host:get("TZ")))
      if ns == nil then self.command:stop(why.message) end
      time = ns
    else
      local at, why = self.command:look(word)
      if at == nil then self.command:stop(word .. ": " .. why) end
      time = When.of(at, "m")
    end
    return function(visit: Visit): boolean
      return When.of(visit.at, "m") > time
    end
  end

  function run_command(self, name: string): Test
    local command = self.command
    local words: mut {string} = {}
    while true do
      local word = self.words[self.at]
      if word == nil then command:stop(name .. " needs a \\; at its end") end
      self.at = self.at + 1
      if word == ";" or (word == "+" and words[#words] == "{}") then
        self.acts, self.runs = true, true
        if word == "+" and name ~= "-exec" then
          command:stop(name .. " takes one file at a time; end it with \\;")
        end
        if word == "+" then return self:gathered(words) end
        break
      end
      words[#words + 1] = word
    end
    if #words == 0 then command:stop(name .. " needs a command") end
    return function(visit: Visit): boolean
      local argv: mut {string} = {}
      local path = if name == "-execdir" then "./" .. visit.name else visit.path end
      local literal = path:gsub("%%", "%%%%")
      for _, word in ipairs(words) do
        argv[#argv + 1] = (word:gsub("{}", literal))
      end
      if name == "-ok" and not command:agreed("`" .. table.concat(argv, " ") .. "`?") then
        return false
      end
      local directory = if name == "-execdir" then (command:path(visit.path:match("^(.*)/[^/]+/*$") or "."):gsub("/%.%f[/%z]", "")) else nil end
      return command.host:start(argv, {}, nil, directory) == 0
    end
  end

  --- `-exec ... {} +`: many files for one run.
  function gathered(self, words: {string}): Test
    local command = self.command
    local held: mut {string} = {}
    local function run()
      if #held == 0 then return end
      local argv: mut {string} = {}
      for i, word in ipairs(words) do
        if i < #words then argv[#argv + 1] = word end
      end
      for _, path in ipairs(held) do
        argv[#argv + 1] = path
      end
      held = {}
      if command.host:start(argv, {}) ~= 0 then command.status = 1 end
    end
    self.last[#self.last + 1] = run
    return function(visit: Visit): boolean
      held[#held + 1] = visit.path
      if #held >= 2000 then run() end
      return true
    end
  end

  function shown(self, format: string): Test
    local command = self.command
    local zone = When.zone(command.host:get("TZ"))
    local text = Syntax.unescape(format, false).text
    local letters: {string: string} = { file = "f", dir = "d", link = "l", fifo = "p", socket = "s" }
    return function(visit: Visit): boolean
      local at = visit.at
      local out = text:gsub("%%([-0-9]*)([TAC]?)(.)", function(width: string, time: string, letter: string): string
        if letter == "%" then return "%" end
        local value: string
        if time ~= "" then
          local ns = When.of(at, if time == "T" then "m" elseif time == "A" then "a" else "c" end)
          value = if letter == "@" then string.format("%d.%09d0", ns // 1000000000, ns % 1000000000) else When.format(ns, "%" .. letter, zone) end
        elseif letter == "p" then
          value = visit.path
        elseif letter == "f" then
          value = visit.name
        elseif letter == "P" then
          value = visit.path:sub(#visit.start + 1):gsub("^/", "")
        elseif letter == "h" then
          value = visit.path:match("^(.*)/[^/]*$") or "."
        elseif letter == "H" then
          value = visit.start
        elseif letter == "s" then
          value = tostring(at.size)
        elseif letter == "k" then
          value = tostring((at.size + 1023) // 1024)
        elseif letter == "m" then
          value = string.format("%o", at.mode & 0xfff)
        elseif letter == "d" then
          value = tostring(visit.depth)
        elseif letter == "y" then
          value = letters[at.kind] or "?"
        elseif letter == "u" then
          value = Owners.user(at.uid)
        elseif letter == "g" then
          value = Owners.group(at.gid)
        elseif letter == "U" then
          value = tostring(at.uid)
        elseif letter == "G" then
          value = tostring(at.gid)
        elseif letter == "i" then
          value = tostring(at.ino)
        elseif letter == "n" then
          value = tostring(at.nlink)
        elseif letter == "l" then
          local to, _ = Fs.readlink(command:path(visit.path))
          value = to or ""
        elseif letter == "t" then
          value = When.format(When.of(at, "m"), "%c", zone)
        else
          return "%" .. width .. letter
        end
        local size = math.tointeger(tonumber(width)) or 0
        local gap = (" "):rep(math.abs(size) - #value)
        return if size < 0 then value .. gap else gap .. value end
      end)
      command.out:write(out)
      return true
    end
  end

  function remove(self): Test
    self.acts, self.inner_first = true, true
    local command = self.command
    return function(visit: Visit): boolean
      if visit.path == "." then return true end
      local path = command:path(visit.path)
      if visit.at.kind == "dir" then
        local done, _, errno = sys.rmdir(path)
        if not done then command:fail(visit.path .. ": " .. sys.errno_message(errno)) end
        return done
      end
      local done, _, errno = sys.unlink(path)
      if not done then command:fail(visit.path .. ": " .. sys.errno_message(errno)) end
      return done
    end
  end

  function primary(self): Test
    local word = self:next_word("find")
    local command = self.command
    if word == "!" or word == "-not" then
      local test = self:primary()
      return function(visit: Visit): boolean return not test(visit) end
    end
    if word == "(" then
      local test = self:either()
      if self.words[self.at] ~= ")" then command:stop("( has no )") end
      self.at = self.at + 1
      return test
    end
    if word == "-name" or word == "-iname" then
      return self:glob(self:next_word(word), false, word == "-iname")
    end
    if word == "-path" or word == "-ipath" or word == "-wholename" then
      return self:glob(self:next_word(word), true, word == "-ipath")
    end
    if word == "-regex" or word == "-iregex" then
      local text = self:next_word(word)
      local source, why = Pattern.of_posix(text, false)
      if source == nil then command:stop(why.message) end
      local pattern, trouble = Pattern.raw("^(?:" .. source .. ")\\z", if word == "-iregex" then "i" else "" end)
      if pattern == nil then command:stop(trouble.message) end
      return function(visit: Visit): boolean return pattern:test(visit.path) end
    end
    if word == "-type" or word == "-xtype" then
      local kinds: {string: string} = { f = "file", d = "dir", l = "link", p = "fifo", s = "socket", b = "block", c = "char" }
      local wanted: mut {string: boolean} = {}
      for letter in self:next_word(word):gmatch("[^,]+") do
        local kind = kinds[letter]
        if kind == nil then
          command:stop("-type takes f, d, l, p, s, b or c, not `" .. letter .. "`")
        end
        wanted[kind] = true
      end
      return function(visit: Visit): boolean
        local at = if word == "-xtype" then command:stat(visit.path) or visit.at else visit.at end
        local bits = at.mode & 0xf000
        local kind = if bits == 0x6000 then "block" elseif bits == 0x2000 then "char" else at.kind end
        return wanted[kind] == true
      end
    end
    if word == "-size" then
      local text = self:next_word(word)
      local digits, unit = text:match("^([-+]?%d+)([bcwkMG]?)$")
      local units: {string: integer} = { [""] = 512, b = 512, c = 1, w = 2, k = 1024, M = 1048576, G = 1073741824 }
      local by = units[unit or "?"]
      if digits == nil or by == nil then
        command:stop("-size: `" .. text .. "` is not a valid size")
      end
      local holds = self:number(word, digits)
      return function(visit: Visit): boolean return holds((visit.at.size + by - 1) // by) end
    end
    if word == "-empty" then
      return function(visit: Visit): boolean
        if visit.at.kind == "file" then return visit.at.size == 0 end
        if visit.at.kind ~= "dir" then return false end
        local names, _ = Fs.list(command:path(visit.path))
        return names ~= nil and #names == 0
      end
    end
    if word == "-mtime" then return self:age(word, "m", 86400) end
    if word == "-mmin" then return self:age(word, "m", 60) end
    if word == "-atime" then return self:age(word, "a", 86400) end
    if word == "-amin" then return self:age(word, "a", 60) end
    if word == "-ctime" then return self:age(word, "c", 86400) end
    if word == "-cmin" then return self:age(word, "c", 60) end
    if word == "-newer" or word == "-newermt" then return self:newer(word) end
    if word == "-links" then
      local holds = self:number(word, self:next_word(word))
      return function(visit: Visit): boolean return holds(visit.at.nlink) end
    end
    if word == "-inum" then
      local holds = self:number(word, self:next_word(word))
      return function(visit: Visit): boolean return holds(visit.at.ino) end
    end
    if word == "-user" or word == "-group" then
      local name = self:next_word(word)
      local id = if word == "-user" then Owners.uid(name) else Owners.gid(name) end
      if id == nil then command:stop("no " .. word:sub(2) .. " `" .. name .. "`") end
      return function(visit: Visit): boolean
        return (if word == "-user" then visit.at.uid else visit.at.gid end) == id
      end
    end
    if word == "-perm" then
      local text = self:next_word(word)
      local how, digits = text:match("^([-/+]?)([0-7]+)$")
      local bits = math.tointeger(tonumber(digits or "", 8))
      if bits == nil then command:stop("-perm takes an octal mode, such as 644, -100 or /111") end
      return function(visit: Visit): boolean
        local mode = visit.at.mode & 0xfff
        if how == "-" then return (mode & bits) == bits end
        if how == "" then return mode == bits end
        return bits == 0 or (mode & bits) ~= 0
      end
    end
    if word == "-readable" or word == "-writable" or word == "-executable" then
      local mode = if word == "-readable" then sys.R_OK elseif word == "-writable" then sys.W_OK else sys.X_OK end
      return function(visit: Visit): boolean
        local ok, _, _ = sys.access(command:path(visit.path), mode)
        return ok
      end
    end
    if word == "-maxdepth" or word == "-mindepth" then
      local n = command:size(self:next_word(word))
      if word == "-maxdepth" then self.most = n else self.least = n end
      return function(_: Visit): boolean return true end
    end
    if word == "-depth" then
      self.inner_first = true
      return function(_: Visit): boolean return true end
    end
    if word == "-xdev" or word == "-mount" then self.one_device = true end
    if word == "-follow" then self.follow = true end
    if word == "-true" or word == "-xdev" or word == "-mount" or word == "-follow" or word == "-noleaf" then
      return function(_: Visit): boolean return true end
    end
    if word == "-false" then return function(_: Visit): boolean return false end end
    if word == "-prune" then
      return function(visit: Visit): boolean
        visit.pruned = true
        return true
      end
    end
    if word == "-quit" then
      return function(_: Visit): boolean
        self.done = true
        return true
      end
    end
    if word == "-print" or word == "-print0" then
      self.acts = true
      local mark = if word == "-print" then "\n" else "\0" end
      return function(visit: Visit): boolean
        command.out:write(visit.path .. mark)
        return true
      end
    end
    if word == "-printf" then
      self.acts = true
      return self:shown(self:next_word(word))
    end
    if word == "-ls" then
      self.acts = true
      return function(visit: Visit): boolean
        return command.host:start({ "ls", "-ld", visit.path }, {}) == 0
      end
    end
    if word == "-delete" then return self:remove() end
    if word == "-exec" or word == "-execdir" or word == "-ok" then return self:run_command(word) end
    command:stop("no test `" .. word .. "`")
  end

  function both(self): Test
    local test = self:primary()
    while true do
      local word = self.words[self.at]
      if word == nil or word == ")" or word == "-o" or word == "-or" or word == "," then
        return test
      end
      if word == "-a" or word == "-and" then self.at = self.at + 1 end
      local left, right = test, self:primary()
      test = function(visit: Visit): boolean return left(visit) and right(visit) end
    end
  end

  function either(self): Test
    local test = self:both()
    while self.words[self.at] == "-o" or self.words[self.at] == "-or" do
      self.at = self.at + 1
      local left, right = test, self:both()
      test = function(visit: Visit): boolean return left(visit) or right(visit) end
    end
    return test
  end
end

local function find(command: Command): integer
  local starts: mut {string} = {}
  local words: mut {string} = {}
  local follow, follow_starts = false, false
  for _, word in ipairs(command.args) do
    if #words > 0 or word == "!" or word == "(" or (word:sub(1, 1) == "-" and #word > 2) then
      words[#words + 1] = word
    elseif word == "-L" then
      follow = true
    elseif word == "-H" then
      follow_starts = true
    elseif word ~= "-P" then
      starts[#starts + 1] = word
    end
  end
  if #starts == 0 then starts[1] = "." end
  local reader: Reader = { command = command, words = words, at = 1, least = 0, most = math.maxinteger, inner_first = false, acts = false, runs = false, last = {}, done = false, one_device = false, follow = follow }
  local test: Test = function(_: Visit): boolean return true end
  if #words > 0 then
    test = reader:either()
    if reader.at <= #words then
      command:stop("`" .. Array.at(words, reader.at) .. "` is not expected here")
    end
  end
  local function visit(path: string, name: string, start: string, depth: integer, above: {sys.Stat}, known?: sys.Stat)
    if reader.done then return end
    Flow.breathe()
    local at = known
    if at == nil and (reader.follow or (follow_starts and depth == 0)) then
      at = command:stat(path)
    end
    if at == nil then
      local found, why = command:look(path, true)
      if found == nil then
        command:fail(path .. ": " .. why)
        return
      end
      at = found
    end
    local here: Visit = { path = path, name = name, start = start, at = at, depth = depth, pruned = false }
    local function judge()
      if depth >= reader.least and test(here) and not reader.acts and not reader.done then
        command.out:write(path .. "\n")
      end
    end
    if not reader.inner_first then judge() end
    if at.kind == "dir" and depth < reader.most and not here.pruned and not reader.done then
      local first = above[1]
      local loops = reader.one_device and first ~= nil and first.dev ~= at.dev
      for _, one in ipairs(above) do
        loops = loops or (one.dev == at.dev and one.ino == at.ino and at.ino ~= 0)
      end
      if not loops then
        local inner: mut {sys.Stat} = {}
        for _, one in ipairs(above) do
          inner[#inner + 1] = one
        end
        inner[#inner + 1] = at
        local names = command:names(path) or {}
        local ahead = if reader.runs then nil else command:ahead(path, names, not reader.follow) end
        for i, one in ipairs(names) do
          if reader.done then break end
          visit(command:join(path, one), one, start, depth + 1, inner, if ahead ~= nil then ahead(i) else nil end)
        end
      end
    end
    if reader.inner_first then judge() end
  end
  for _, start in ipairs(starts) do
    visit(start, command:base(start), start, 0, {})
  end
  for _, run in ipairs(reader.last) do
    run()
  end
  return command.status
end

local Find: Commands.Applets = {
  find = { usage = "[DIR]... [-name GLOB] [-type f|d|l] [-size N] [-mtime N] [-maxdepth N] [-exec COMMAND {} \\;] [-delete]", about = "find files by name, kind, size or age", run = find },
}

return Find
