--- Commands about the shell's machine, its time, its variables and other commands.

local Arithmetic = require("internal.shell.arithmetic")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Machine = require("internal.shell.machine")
local Owners = require("internal.shell.owners")
local Pattern = require("internal.shell.pattern")
local Proc = require("cosmic.proc")
local Programs = require("internal.shell.programs")
local Time = require("cosmic.time")
local Store = require("cosmic.store")
local When = require("internal.shell.when")
local sys = require("cosmic.sys")

local type Command = Commands.Command

local function env(command: Command): integer
  local options = command:options("iu:0", { ["ignore-environment"] = "i", unset = "u" }, true)
  local vars: mut {string: string} = if options:has("i") then {} else command.host:environment() end
  for _, name in ipairs(options.every["u"] or {}) do
    vars[name] = nil
  end
  local words: mut {string} = Commands.after(options.words, 0)
  if words[1] == "-" then
    vars = {}
    table.remove(words, 1)
  end
  while true do
    local name, value = (words[1] or ""):match("^([^=]+)=(.*)$")
    if name == nil or value == nil then break end
    vars[name] = value
    table.remove(words, 1)
  end
  if #words > 0 then return command.host:start(words, {}, vars) end
  local names: mut {string} = {}
  for name in pairs(vars) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    command.out:write(name .. "=" .. (vars[name] or "") .. (if options:has("0") then "\0" else "\n" end))
  end
  return 0
end

--- `2`, `1.5m` or `3h` in nanoseconds.
local function length(command: Command, text: string): integer
  -- A hundred million seconds are more than three years, and as good as no end.
  local longest <const> = 100000000000000000
  if text:lower() == "infinity" or text:lower() == "inf" then return longest end
  local digits, unit = text:match("^([%d.]+)([smhd]?)$")
  local n = tonumber(digits or "")
  local by: {string: integer} = { [""] = 1, s = 1, m = 60, h = 3600, d = 86400 }
  if n == nil then
    command:misused("`" .. text .. "` is not a valid duration; write 2, 0.5 or 3m")
  end
  local ns = n * (by[unit or ""] or 1) * 1e9
  return if ns >= longest then longest else math.tointeger(math.floor(ns)) or 0 end
end

local function date(command: Command): integer
  local options = command:options("uRI::r:d:s:D:", { ["iso-8601"] = "I", utc = "u", universal = "u", date = "d", reference = "r", set = "s", ["rfc-email"] = "R", ["rfc-2822"] = "R" })
  if options:has("s") then command:stop("cannot set the system clock") end
  local zone = if options:has("u") then nil else When.zone(command.host:get("TZ")) end
  local ns = Clock.now_ns()
  local text, file = options.values["d"], options.values["r"]
  if text ~= nil then
    local parsed, why = When.parse(text, zone)
    if parsed == nil then command:stop(why.message) end
    ns = parsed
  elseif file ~= nil then
    local at = command:stat(file)
    if at == nil then command:stop(file .. ": No such file or directory") end
    ns = When.of(at, "m")
  end
  local iso = options.values["I"]
  local exact: {string: string} = {
    [""] = "%F", date = "%F", hours = "%FT%H%:z", minutes = "%FT%H:%M%:z", seconds = "%FT%T%:z", ns = "%FT%T,%N%:z",
  }
  if iso ~= nil and exact[iso] == nil then
    command:misused("-I takes date, hours, minutes, seconds or ns")
  end
  local format = options.words[1]
  if format ~= nil and format:sub(1, 1) ~= "+" then
    command:misused("a format must start with +, such as +%Y-%m-%d")
  end
  local wanted = if format ~= nil then format:sub(2) elseif options:has("R") then "%a, %d %b %Y %H:%M:%S %z" elseif iso ~= nil then exact[iso] or "%F" else "%a %b %e %H:%M:%S %Z %Y" end
  command.out:write(When.format(ns, wanted, zone) .. "\n")
  return 0
end

local function cal(command: Command): integer
  local options = command:options("my")
  local now = Time.civil(Clock.now_ns(), When.zone(command.host:get("TZ")))
  local words = options.words
  local year, month = now.year, now.month
  local whole = options:has("y") or #words == 1
  if #words > 0 then
    local last = math.tointeger(tonumber(Array.at(words, #words)))
    if last == nil or last < 1 or last > 9999 then
      command:stop("year must be between 1 and 9999")
    end
    year = last
  end
  if #words > 1 then
    local first = math.tointeger(tonumber(Array.at(words, 1)))
    if first == nil or first < 1 or first > 12 then
      command:stop("month must be between 1 and 12")
    end
    month = first
  end
  local first_day = if options:has("m") then 1 else 0 end
  local function page(y: integer, m: integer, title: string): {string}
    local out: mut {string} = {}
    out[1] = (" "):rep((20 - #title) // 2) .. title
    out[#out + 1] = if first_day == 1 then "Mo Tu We Th Fr Sa Su" else "Su Mo Tu We Th Fr Sa" end
    local start, _ = When.parse(string.format("%04d-%02d-01", y, m))
    local next_y, next_m = if m == 12 then y + 1 else y end, if m == 12 then 1 else m + 1 end
    local stop, _ = When.parse(string.format("%04d-%02d-01", next_y, next_m))
    if start == nil or stop == nil then return out end
    local days = (stop - start) // 86400000000000
    local lead = (Time.civil(start).weekday - first_day) % 7
    local line = ("   "):rep(lead)
    for day = 1, days do
      line = line .. string.format("%2d", day)
      if (lead + day) % 7 == 0 or day == days then
        out[#out + 1] = line
        line = ""
      else
        line = line .. " "
      end
    end
    return out
  end
  if not whole then
    for _, line in ipairs(page(year, month, (When.months[month] or "") .. " " .. tostring(year))) do
      command.out:write(line .. "\n")
    end
    return 0
  end
  command.out:write((" "):rep(30) .. tostring(year) .. "\n")
  for row = 0, 3 do
    local pages: mut {{string}} = {}
    for column = 1, 3 do
      local one = page(year, row * 3 + column, When.months[row * 3 + column] or "")
      pages[#pages + 1] = one
    end
    command.out:write("\n")
    for i = 1, 8 do
      local parts: mut {string} = {}
      for _, one in ipairs(pages) do
        local text = one[i] or ""
        parts[#parts + 1] = text .. (" "):rep(20 - #text)
      end
      local line = table.concat(parts, "  "):gsub("%s+$", "")
      if line ~= "" then command.out:write(line .. "\n") end
    end
  end
  return 0
end

--- The grammar of `expr`, a word at a time.
local class Sums
  command: Command
  words: {string}
  mut at: integer

  function whole(self, text: string): integer
    local n = if text:find("^%-?%d+$") ~= nil then math.tointeger(tonumber(text)) else nil end
    if n == nil then self.command:stop("`" .. text .. "` is not a number", 2) end
    return n
  end

  function primary(self): string
    local word = self.words[self.at]
    if word == nil then self.command:stop("a word is missing", 2) end
    self.at = self.at + 1
    if word == "(" then
      local value = self:either()
      if self.words[self.at] ~= ")" then self.command:stop("( has no )", 2) end
      self.at = self.at + 1
      return value
    end
    if word == "length" and self.words[self.at] ~= nil then
      local text = self:primary()
      return tostring(utf8.len(text) or #text)
    end
    if word == "match" and self.words[self.at + 1] ~= nil then
      local text = self:primary()
      return self:matched(text, self:primary())
    end
    if word == "substr" and self.words[self.at + 2] ~= nil then
      local text = self:primary()
      local from, count = self:whole(self:primary()), self:whole(self:primary())
      if from < 1 or count < 1 then return "" end
      return text:sub(from, from + count - 1)
    end
    if word == "index" and self.words[self.at + 1] ~= nil then
      local text, set = self:primary(), self:primary()
      for i = 1, #text do
        if set:find(text:sub(i, i), 1, true) ~= nil then return tostring(i) end
      end
      return "0"
    end
    return word
  end

  function matched(self, text: string, expression: string): string
    local source, why = Pattern.of_posix(expression, false)
    if source == nil then self.command:stop(why.message, 2) end
    local pattern, trouble = Pattern.raw("^(?:" .. source .. ")", "")
    if pattern == nil then self.command:stop(trouble.message, 2) end
    local found = pattern:find(text)
    local groups = expression:find("\\(", 1, true) ~= nil
    if found == nil then return if groups then "" else "0" end end
    if groups then return found:group(1) or "" end
    return tostring(found.stop - found.start + 1)
  end

  function binary(self, ops: string, next_level: function(Sums): string, apply: function(string, string, string): string): string
    local value = next_level(self)
    while true do
      local op = self.words[self.at]
      if op == nil or ops:find(" " .. op .. " ", 1, true) == nil then return value end
      self.at = self.at + 1
      value = apply(op, value, next_level(self))
    end
  end

  function match(self): string
    return self:binary(" : ", function(sums: Sums): string return sums:primary() end, function(_: string, a: string, b: string): string
      return self:matched(a, b)
    end)
  end

  function product(self): string
    return self:binary(" * / % ", function(sums: Sums): string return sums:match() end, function(op: string, a: string, b: string): string
      local x, y = self:whole(a), self:whole(b)
      if y == 0 and op ~= "*" then self.command:stop("division by zero", 2) end
      local value, why = Arithmetic.value(tostring(x) .. " " .. op .. " " .. tostring(y), { get = function(_: string): string
        return ""
      end, set = function(_: string, _: string) end })
      if value == nil then self.command:stop(why.message, 2) end
      return tostring(value)
    end)
  end

  function total(self): string
    return self:binary(" + - ", function(sums: Sums): string return sums:product() end, function(op: string, a: string, b: string): string
      local x, y = self:whole(a), self:whole(b)
      return tostring(if op == "+" then x + y else x - y end)
    end)
  end

  function compared(self): string
    return self:binary(" = == != < <= > >= ", function(sums: Sums): string return sums:total() end, function(op: string, a: string, b: string): string
      local x, y = math.tointeger(tonumber(a)), math.tointeger(tonumber(b))
      local way = if x ~= nil and y ~= nil then (if x < y then -1 elseif x > y then 1 else 0 end) else (if a < b then -1 elseif a > b then 1 else 0 end) end
      local yes = if op == "=" or op == "==" then way == 0 elseif op == "!=" then way ~= 0 elseif op == "<" then way < 0 elseif op == "<=" then way <= 0 elseif op == ">" then way > 0 else way >= 0 end
      return if yes then "1" else "0" end
    end)
  end

  function both(self): string
    return self:binary(" & ", function(sums: Sums): string return sums:compared() end, function(_: string, a: string, b: string): string
      return if a == "" or a == "0" or b == "" or b == "0" then "0" else a end
    end)
  end

  function either(self): string
    return self:binary(" | ", function(sums: Sums): string return sums:both() end, function(_: string, a: string, b: string): string
      if a ~= "" and a ~= "0" then return a end
      return if b == "" then "0" else b end
    end)
  end
end

local function expr(command: Command): integer
  if #command.args == 0 then command:misused("give an expression") end
  local sums: Sums = { command = command, words = command.args, at = 1 }
  local value = sums:either()
  local left = command.args[sums.at]
  if left ~= nil then command:stop("`" .. left .. "` is not expected here", 2) end
  command.out:write(value .. "\n")
  return if value == "" or value == "0" then 1 else 0 end
end

--- The words of `text`, in which quotes and backslashes keep blanks, as `xargs` reads them.
local function quoted_words(command: Command, text: string): mut {string}
  local items: mut {string} = {}
  local part: mut {string}? = nil
  local at = 1
  while at <= #text do
    local ch = text:sub(at, at)
    if ch:find("%s") ~= nil then
      if part ~= nil then items[#items + 1] = table.concat(part) end
      part = nil
      at = at + 1
    else
      local piece = part or {}
      part = piece
      if ch == "'" or ch == "\"" then
        local stop = text:find(ch, at + 1, true)
        if stop == nil then
          command:stop("a " .. ch .. " is not closed; use -0 for literal names")
        end
        piece[#piece + 1] = text:sub(at + 1, stop - 1)
        at = stop + 1
      elseif ch == "\\" then
        piece[#piece + 1] = text:sub(at + 1, at + 1)
        at = at + 2
      else
        local run = text:match("^[^%s'\"\\]+", at) or ch
        piece[#piece + 1] = run
        at = at + #run
      end
    end
  end
  if part ~= nil then items[#items + 1] = table.concat(part) end
  return items
end

local function xargs(command: Command): integer
  local options = command:options("0rtn:I:i:L:P:d:s:E:x", { null = "0", ["no-run-if-empty"] = "r", ["max-args"] = "n", replace = "I", delimiter = "d", ["max-procs"] = "P" }, true)
  local words = options.words
  if #words == 0 then words = { "echo" } end
  local items: mut {string} = {}
  local groups: mut {{string}} = {}
  local replace = options.values["I"]
  local mark = if options:has("0") then "\0" else options.values["d"] end
  local by_line = command:count(options, "L", 0)
  if by_line > 0 and mark == nil and replace == nil then
    local group: mut {string} = {}
    local lines = 0
    for line in command.input:all():gmatch("[^\n]+") do
      local found = quoted_words(command, line)
      if #found == 0 then continue end
      for _, item in ipairs(found) do
        group[#group + 1] = item
      end
      -- A line that ends in a blank goes on in the next.
      if line:find("[ \t]$") == nil then lines = lines + 1 end
      if lines == by_line then
        groups[#groups + 1] = group
        group, lines = {}, 0
      end
    end
    if #group > 0 then groups[#groups + 1] = group end
  elseif mark ~= nil or replace ~= nil then
    if mark == "\\n" then
      mark = "\n"
    elseif mark == "\\0" then
      mark = "\0"
    elseif mark == "\\t" then
      mark = "\t"
    end
    while true do
      local item = command.input:upto(mark or "\n")
      if item == false then break end
      if mark == nil then item = item:gsub("^%s+", "") end
      if mark ~= nil or item ~= "" then items[#items + 1] = item end
    end
  else
    items = quoted_words(command, command.input:all())
  end
  local lines: mut {{string}} = {}
  if replace ~= nil then
    for _, item in ipairs(items) do
      local line: mut {string} = {}
      for _, word in ipairs(words) do
        line[#line + 1] = (word:gsub(replace:gsub("%W", "%%%0"), (item:gsub("%%", "%%%%"))))
      end
      lines[#lines + 1] = line
    end
  elseif #groups > 0 then
    for _, group in ipairs(groups) do
      local line: mut {string} = Commands.after(words, 0)
      for _, item in ipairs(group) do
        line[#line + 1] = item
      end
      lines[#lines + 1] = line
    end
  else
    local most = if by_line > 0 then by_line else command:count(options, "n", 5000) end
    if most < 1 then command:stop("-n must be at least 1") end
    local at = 1
    while at <= #items or (#lines == 0 and #items == 0 and not options:has("r")) do
      local line: mut {string} = Commands.after(words, 0)
      local size = 0
      local count = 0
      while at <= #items and count < most and (size < 100000 or count == 0) do
        local item = Array.at(items, at)
        line[#line + 1] = item
        size = size + #item + 1
        count = count + 1
        at = at + 1
      end
      lines[#lines + 1] = line
      if #items == 0 then break end
    end
  end
  local worst = 0
  local stopped = false
  local nothing = Flow.reader(Flow.text(""))
  local function run(line: {string})
    if options:has("t") then
      command.err:write(table.concat(line, " ") .. "\n")
      command.err:flush()
    end
    local status = command.host:start(line, { [0] = nothing })
    if status == 126 or status == 127 then
      worst = status
    elseif status == 255 then
      -- The command says that no other is to run.
      worst, stopped = 124, true
    elseif status ~= 0 then
      worst = math.max(worst, 123)
    end
  end
  local beside = math.min(command:count(options, "P", 1), 64)
  if beside < 1 then beside = 64 end
  if beside == 1 then
    for _, line in ipairs(lines) do
      run(line)
      if stopped or worst == 126 or worst == 127 then break end
    end
    return worst
  end
  local at = 0
  command:together(beside, function()
    while true do
      at = at + 1
      local line = lines[at]
      if line == nil or stopped then return end
      run(line)
    end
  end)
  return worst
end

local function timeout(command: Command): integer
  local options = command:options("s:k:p", { signal = "s", ["kill-after"] = "k", ["preserve-status"] = "p" }, true)
  local words: mut {string} = Commands.after(options.words, 0)
  local text = table.remove(words, 1)
  if text == nil or #words == 0 then command:misused("give a time and a command") end
  local time = length(command, text)
  local function start(): integer return command.host:start(words, {}) end
  if time == 0 then return start() end
  local status = command:limited(time, start)
  if status ~= nil then return status end
  local signal = (options.values["s"] or "TERM"):upper():gsub("^SIG", "")
  local killed = signal == "KILL" or signal == "9"
  if options:has("p") then return if killed then 137 else 143 end end
  return if killed then 137 else 124 end
end

local function watch(command: Command): integer
  local options = command:options("n:t", { interval = "n", ["no-title"] = "t" }, true)
  if #options.words == 0 then command:misused("give a command") end
  local every = length(command, options.values["n"] or "2")
  local line = table.concat(options.words, " ")
  while true do
    command.out:write("\27[H\27[2J")
    if not options:has("t") then
      command.out:write("Every " .. (options.values["n"] or "2") .. "s: " .. line .. "\n\n")
    end
    command.out:flush()
    command.host:start({ "eval", line }, {})
    command:pause(every)
  end
end

local function uname(command: Command): integer
  local options = command:options("asnrvmpio", { all = "a", ["kernel-name"] = "s", nodename = "n", machine = "m", ["kernel-release"] = "r", ["kernel-version"] = "v", ["operating-system"] = "o" })
  local at, _ = sys.uname()
  if at == nil then command:stop("cannot read system information") end
  local system, release, version = at.sysname, at.release, at.version
  if Machine.in_wasm() then
    -- WebAssembly has no system to name: `cosmic` is what the programs here run on.
    system, release, version = "cosmic", Store.meta("released_as") or "0", "WebAssembly"
  end
  local out: mut {string} = {}
  local function add(letters: string, text: string)
    for letter in letters:gmatch(".") do
      if options:has(letter) then
        out[#out + 1] = text
        return
      end
    end
  end
  if #options.order == 0 then out[1] = system end
  add("as", system)
  add("an", Programs.host())
  add("ar", release)
  add("av", version)
  add("ampi", at.machine)
  add("ao", if system == "Linux" then "GNU/Linux" else system end)
  command.out:write(table.concat(out, " ") .. "\n")
  return 0
end

local function me(command: Command): string
  return if Machine.in_wasm() and command.host:get("USER") ~= nil then command.host:get("USER")! else Owners.user(sys.geteuid()) end
end

local function id(command: Command): integer
  local options = command:options("ugGnr")
  local uid, gid = sys.geteuid(), sys.getegid()
  local name = options.words[1]
  if name ~= nil then
    local user, _ = Proc.user(name)
    if user == nil then command:stop("no user `" .. name .. "`") end
    uid, gid = user.uid, user.gid
  end
  local groups: mut {integer} = { gid }
  if name == nil then
    local more, _ = sys.getgroups()
    for _, one in ipairs(more or {}) do
      if one ~= gid then groups[#groups + 1] = one end
    end
  end
  local function shown(n: integer, text: string): string
    return if options:has("n") then text else tostring(n) end
  end
  if options:has("u") then
    command.out:write(shown(uid, Owners.user(uid)) .. "\n")
  elseif options:has("g") then
    command.out:write(shown(gid, Owners.group(gid)) .. "\n")
  else
    local parts: mut {string} = {}
    for _, one in ipairs(groups) do
      parts[#parts + 1] = if options:has("G") then shown(one, Owners.group(one)) else tostring(one) .. "(" .. Owners.group(one) .. ")" end
    end
    if options:has("G") then
      command.out:write(table.concat(parts, " ") .. "\n")
    else
      command.out:write("uid=" .. tostring(uid) .. "(" .. Owners.user(uid) .. ") gid=" .. tostring(gid) .. "(" .. Owners.group(gid) .. ") groups=" .. table.concat(parts, ",") .. "\n")
    end
  end
  return 0
end

--- What a file of /proc says, or the command ends: only Linux has them.
local function proc(command: Command, name: string): string
  local text, _ = Fs.read("/proc/" .. name)
  if text == nil then
    command:stop("not available on this system; requires Linux /proc/" .. name)
  end
  return text
end

local function ps(command: Command): integer
  local names, _ = Fs.list("/proc")
  local jobs = Machine.in_page()
  if names == nil or jobs then
    command:stop("this system does not list processes; use `jobs` for this shell's jobs")
  end
  command.out:write("  PID USER     COMMAND\n")
  local pids: mut {integer} = {}
  for _, name in ipairs(names) do
    local pid = math.tointeger(tonumber(name))
    if pid ~= nil then pids[#pids + 1] = pid end
  end
  table.sort(pids)
  for _, pid in ipairs(pids) do
    local place = "/proc/" .. tostring(pid)
    local at, _ = Fs.stat(place)
    local line, _ = Fs.read(place .. "/cmdline")
    local short, _ = Fs.read(place .. "/comm")
    if at ~= nil and line ~= nil then
      local text = line:gsub("%z+$", ""):gsub("%z", " ")
      if text == "" then text = "[" .. (short or ""):gsub("\n", "") .. "]" end
      local width = command:columns()
      local row = string.format("%5d %-8s %s", pid, Owners.user(at.uid), (text:gsub("%c", " ")))
      command.out:write((if width ~= nil then row:sub(1, width) else row end) .. "\n")
    end
  end
  return 0
end

local function uptime(command: Command): integer
  local up = tonumber(proc(command, "uptime"):match("^[%d.]+") or "") or 0
  local busy = proc(command, "loadavg"):match("^%S+ %S+ %S+") or ""
  local minutes = math.tointeger(up // 60) or 0
  local days, hours = minutes // 1440, (minutes // 60) % 24
  command.out:write(" " .. When.format(Clock.now_ns(), "%H:%M:%S", When.zone(command.host:get("TZ"))) .. " up " .. (if days > 0 then tostring(days) .. " days, " else "" end) ..
      string.format("%d:%02d", hours, minutes % 60) .. ",  load average: " .. busy:gsub(" ", ", ") .. "\n")
  return 0
end

local function free(command: Command): integer
  local options = command:options("bkmgh")
  local text = proc(command, "meminfo")
  local by = if options:has("b") then 1 elseif options:has("m") then 1048576 elseif options:has("g") then 1073741824 else 1024 end
  local function of(name: string): integer
    return ((math.tointeger(tonumber(text:match(name .. ":%s*(%d+)") or "")) or 0) * 1024) // by
  end
  local total, unused, cached = of("MemTotal"), of("MemFree"), of("Cached") + of("Buffers") + of("SReclaimable")
  command.out:write(string.format("%19s %11s %11s %11s %11s %11s\n", "total", "used", "free", "shared", "buff/cache", "available"))
  command.out:write(string.format("Mem:    %11d %11d %11d %11d %11d %11d\n", total, total - unused - cached, unused, of("Shmem"), cached, of("MemAvailable")))
  command.out:write(string.format("Swap:   %11d %11d %11d\n", of("SwapTotal"), of("SwapTotal") - of("SwapFree"), of("SwapFree")))
  return 0
end

local System: Commands.Applets = {
  env = { usage = "[-i] [-u NAME] [NAME=VALUE]... [COMMAND [WORD]...]", about = "print the environment, or run a command in another", run = env },
  printenv = { usage = "[NAME]...", about = "print environment variables", run = function(command: Command): integer
    if #command.args == 0 then return env(command) end
    local vars = command.host:environment()
    for _, name in ipairs(command.args) do
      local value = vars[name]
      if value == nil then command.status = 1 else command.out:write(value .. "\n") end
    end
    return command.status
  end },
  sleep = { usage = "TIME...", about = "wait: 2, 0.5, 3m", run = function(command: Command): integer
    if #command.args == 0 then command:misused("give a time") end
    local total = 0
    for _, text in ipairs(command:options("").words) do
      total = total + length(command, text)
    end
    command:pause(total)
    return 0
  end },
  usleep = { usage = "MICROSECONDS", about = "wait", run = function(command: Command): integer
    command:pause(command:size(command.args[1] or "0") * 1000)
    return 0
  end },
  date = { usage = "[-uR] [-d TIME] [-r FILE] [+FORMAT]", about = "print the time", run = date },
  cal = { usage = "[-my] [[MONTH] YEAR]", about = "print a calendar", run = cal },
  expr = { usage = "EXPRESSION", about = "evaluate an expression", run = expr },
  xargs = { usage = "[-0rt] [-n COUNT] [-I TEXT] [-L LINES] [-P COUNT] [-d MARK] [COMMAND [WORD]...]", about = "run a command with words from the input", run = xargs },
  timeout = { usage = "TIME COMMAND [WORD]...", about = "run a command, and end it after a time", run = timeout },
  watch = { usage = "[-n SECONDS] [-t] COMMAND [WORD]...", about = "run a command again and again", run = watch },
  nohup = { usage = "COMMAND [WORD]...", about = "run a command", run = function(command: Command): integer
    if #command.args == 0 then command:misused("give a command") end
    return command.host:start(command.args, {})
  end },
  sh = { usage = "[--inferno] [-eux] [-c COMMANDS | FILE] [WORD]...", about = "run commands in a shell of their own", run = function(command: Command): integer
    if command.args[1] == "--inferno" then
      return command.host:start({ "cosmic", "sh", table.unpack(command.args) }, {})
    end
    return command.host:shell(command.args)
  end },
  uname = { usage = "[-asnrvmo]", about = "print system information", run = uname },
  arch = { usage = "", about = "print the machine architecture", run = function(command: Command): integer
    return uname(Commands.with(command, { "-m" }))
  end },
  hostname = { usage = "[-s]", about = "print the host name", run = function(command: Command): integer
    local options = command:options("sf")
    if #options.words > 0 then command:stop("cannot set the host name") end
    local name = Programs.host()
    command.out:write((if options:has("s") then name:match("^[^.]*") or name else name end) .. "\n")
    return 0
  end },
  whoami = { usage = "", about = "print the user name", run = function(command: Command): integer
    command.out:write(me(command) .. "\n")
    return 0
  end },
  id = { usage = "[-ugGn] [USER]", about = "print the user and groups", run = id },
  groups = { usage = "", about = "print the user's groups", run = function(command: Command): integer
    return id(Commands.with(command, { "-Gn" }))
  end },
  nproc = { usage = "", about = "print the number of processors", run = function(command: Command): integer
    command.out:write(tostring(Proc.cpu_count()) .. "\n")
    return 0
  end },
  tty = { usage = "[-s]", about = "print the terminal's name", run = function(command: Command): integer
    local open = command.host:descriptor(0)
    local name: string? = nil
    if open ~= nil and open.fd ~= nil then
      local found, _ = sys.ttyname(open.fd)
      name = found
    end
    if not command:options("s"):has("s") then command.out:write((name or "not a tty") .. "\n") end
    return if name == nil then 1 else 0 end
  end },
  ps = { usage = "", about = "list the processes", run = ps },
  uptime = { usage = "", about = "print how long the system has been running", run = uptime },
  free = { usage = "[-bkmg]", about = "show free and used memory", run = free },
  sync = { usage = "", about = "flush files to disk", run = function(command: Command): integer
    for _, name in ipairs(command.args) do
      local ok, why = Fs.sync_dir(command:path(name))
      command:did(name, ok, why)
    end
    return command.status
  end },
  clear = { usage = "", about = "clear the terminal", run = function(command: Command): integer
    command.out:write("\27[H\27[2J")
    return 0
  end },
  reset = { usage = "", about = "reset the terminal", run = function(command: Command): integer
    command.out:write("\27c")
    return 0
  end },
}

return System
