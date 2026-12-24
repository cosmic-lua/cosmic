--- The commands that act on the shell itself.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Format = require("internal.shell.format")
local Fs = require("cosmic.fs")
local Number = require("internal.shell.arithmetic")
local type Shells = require("internal.shell.shell")
local String = require("cosmic.string")
local Syntax = require("internal.shell.syntax")
local Test = require("internal.shell.test")
local sys = require("cosmic.sys")

local type Command = Commands.Command
local type Shell = Shells.Shell

local SIGNALS <const>: {string: integer} = {
  HUP = 1, INT = 2, QUIT = 3, ILL = 4, TRAP = 5, ABRT = 6, KILL = 9, SEGV = 11, PIPE = 13, ALRM = 14, TERM = 15,
}

local OPTIONS <const>: {string: string} = {
  allexport = "a", errexit = "e", noglob = "f", noexec = "n", nounset = "u", verbose = "v", xtrace = "x", noclobber = "C",
  pipefail = "pipefail",
}

--- The time this process has used of a processor, or 0 on a host that does not count it.
local function cpu_ns(): integer
  local ok, ns = pcall(Clock.cpu_ns)
  return if ok then ns else 0 end
end

--- A path without `.`, `..` and doubled slashes.
local function normal(path: string): string
  local out: mut {string} = {}
  for step in path:gmatch("[^/]+") do
    if step == ".." then
      out[#out] = nil
    elseif step ~= "." then
      out[#out + 1] = step
    end
  end
  return "/" .. table.concat(out, "/")
end

--- The whole number that `text` is, or the command ends.
local function whole(command: Command, text: string): integer
  local n = Number.number(text)
  if n == nil then command:stop("`" .. text .. "` is no number", 2) end
  return n
end

--- Splits `name=value`.
local function pair_of(command: Command, word: string): string, string?
  local name, value = word:match("^([%a_][%w_]*)=(.*)$")
  if name ~= nil then return name, value end
  if word:find("^[%a_][%w_]*$") == nil then command:stop("`" .. word .. "` is no name", 2) end
  return word, nil
end

local function sorted<V>(map: {string: V}): {string}
  local names: mut {string} = {}
  for name in pairs(map) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

local function leave_loop(how: "break" | "continue"): Shells.Builtin
  return function(shell: Shell, command: Command): integer
    local levels = whole(command, command.args[1] or "1")
    if shell.loops == 0 then return 0 end
    shell.leaving = how
    shell.levels = math.max(1, math.min(levels, shell.loops))
    return 0
  end
end

local function nothing(_: Shell, _: Command): integer return 0 end

local function source(shell: Shell, command: Command): integer
  local name = command.args[1]
  if name == nil then command:misused("name a file of commands") end
  local text, why = Fs.read(command:path(name))
  if text == nil then command:stop(name .. ": " .. why.message) end
  local args = shell.args
  if #command.args > 1 then shell.args = Commands.after(command.args, 1) end
  local status = shell:source(text)
  shell.args = args
  if shell.leaving == "return" then
    shell.leaving = nil
    return shell.levels
  end
  return status
end

local function test(_: Shell, command: Command): integer return Test.run(command) end

--- Lists or sets variables that are exported or read only.
local function declares(fixed: boolean): Shells.Builtin
  return function(shell: Shell, command: Command): integer
    local options = command:options("pn")
    if #options.words == 0 then
      for _, name in ipairs(sorted(shell.vars)) do
        local held = shell.vars[name]
        if held ~= nil and (if fixed then held.fixed else held.exported end) then
          local value = held.value
          command.out:write(command.name .. " " .. name .. (if value ~= nil then "=" .. Syntax.quote(value) else "" end) .. "\n")
        end
      end
      return 0
    end
    for _, word in ipairs(options.words) do
      local name, value = pair_of(command, word)
      if fixed then
        if value ~= nil then shell:set(name, value) end
        local held = shell.vars[name] or { value = nil, exported = false, fixed = true }
        held.fixed = true
        shell.vars[name] = held
      elseif options:has("n") then
        local held = shell.vars[name]
        if held ~= nil then held.exported = false end
      else
        shell:export(name, value)
      end
    end
    return 0
  end
end

--- What `name` would run, in words, or nil. `path` is where a program is.
local function kind_of(shell: Shell, name: string): {what: string, path: string}?
  if shell.aliases[name] ~= nil then
    return { what = name .. " is an alias for " .. (shell.aliases[name] or ""), path = "alias " .. name .. "=" .. Syntax.quote(shell.aliases[name] or "") }
  end
  if shell.functions[name] ~= nil then return { what = name .. " is a function", path = name } end
  if shell.builtins[name] ~= nil or name == "exec" then
    return { what = name .. " is a command of the shell", path = name }
  end
  if shell.applet(name) ~= nil then
    return { what = name .. " is a command of cosmic's", path = name }
  end
  local found: string? = nil
  if name:find("/", 1, true) ~= nil then
    local there, _ = Fs.stat(shell:place(name))
    if there ~= nil and there.kind == "file" then found = name end
  else
    found = shell.session.find(name, shell:get("PATH") or "")
  end
  if found == nil then return nil end
  return { what = name .. " is " .. found, path = found }
end

local function job_of(shell: Shell, command: Command, word: string): Shells.Job?
  local id = math.tointeger(tonumber((word:gsub("^%%", "")))) or shell.session.last_job
  if word:find("^%%?%d+$") == nil and word ~= "%%" and word ~= "%+" then
    command:stop("`" .. word .. "` is no job", 2)
  end
  return shell.session.jobs[id]
end

local function wait_for(shell: Shell, job: Shells.Job): integer
  local ok, why = job.task:join()
  if ok == nil and shell.session.jobs[job.id] ~= nil and job.status == nil then
    if job.task:has_ended() then return 130 end
    Flow.give_up(why)
  end
  return job.status or 130
end

--- The words of `line`, cut for `count` variables as `read` cuts them: `\` takes away the meaning of what follows it.
local function cut(line: string, count: integer, ifs: string, raw: boolean): {string}
  local out: mut {string} = {}
  local at = 1
  local blank = ifs:gsub("[^ \t\n]", "")
  local function passes()
    while at <= #line and String.contains(blank, line:sub(at, at)) do at = at + 1 end
  end
  passes()
  while #out < count - 1 and at <= #line do
    local word: mut {string} = {}
    while at <= #line do
      local ch = line:sub(at, at)
      if ch == "\\" and not raw then
        word[#word + 1] = line:sub(at + 1, at + 1)
        at = at + 2
      elseif String.contains(ifs, ch) then
        passes()
        local mark = line:sub(at, at)
        if mark ~= "" and String.contains(ifs, mark) then
          at = at + 1
          passes()
        end
        break
      else
        word[#word + 1] = ch
        at = at + 1
      end
    end
    out[#out + 1] = table.concat(word)
  end
  if at <= #line then
    local rest = line:sub(at)
    while rest ~= "" and String.contains(blank, rest:sub(-1)) and (raw or rest:sub(-2, -2) ~= "\\") do
      rest = rest:sub(1, -2)
    end
    if not raw then rest = rest:gsub("\\(.)", "%1") end
    -- One mark at the end of the last word goes too, where no other is in it.
    local head, mark = rest:match("^(.*)(.)$")
    if head ~= nil and mark ~= nil and String.contains(ifs, mark) and not String.contains(blank, mark) and head:find(mark, 1, true) == nil then
      rest = head
    end
    out[#out + 1] = rest
  end
  return out
end

local function read(shell: Shell, command: Command): integer
  local options = command:options("rsp:d:n:N:t:u:")
  local prompt = options.values["p"]
  if options:has("t") then
    command:stop("this shell has no time limit for read; use `timeout`", 2)
  end
  if prompt ~= nil then
    command.err:write(prompt)
    command.err:flush()
  end
  local input = command.input
  if options:has("u") then
    local open = shell.fds[command:count(options, "u", 0)]
    local other = if open ~= nil then open.input else nil end
    if other == nil then command:stop("Bad file descriptor") end
    input = other
  end
  local raw = options:has("r")
  local mark = options.values["d"] or "\n"
  if mark == "" then mark = "\0" end
  local line = ""
  local whole_line = true
  if options:has("n") or options:has("N") then
    local count = command:count(options, if options:has("n") then "n" else "N" end, 1)
    while #line < count do
      local one = input:take(1)
      if one == "" then
        whole_line = line ~= ""
        break
      end
      if one == mark and options:has("n") then break end
      line = line .. one
    end
  else
    while true do
      local part, ended = input:upto(mark:sub(1, 1))
      if part == false then
        whole_line = false
        break
      end
      line = line .. part
      whole_line = ended
      -- A backslash joins the next line.
      local slashes = line:match("\\*$") or ""
      if raw or not ended or #slashes % 2 == 0 then break end
      line = line:sub(1, -2)
    end
  end
  local names = options.words
  if #names == 0 then names = { "REPLY" } end
  local words = if #names == 1 and options.words[1] == nil then { if raw then line else (line:gsub("\\(.)", "%1")) end } else cut(line, #names, shell:separators(), raw) end
  for i, name in ipairs(names) do
    local var, _ = pair_of(command, name)
    shell:set(var, words[i] or "")
  end
  return if whole_line then 0 else 1 end
end

local function getopts(shell: Shell, command: Command): integer
  local letters, name = command.args[1], command.args[2]
  if letters == nil or name == nil then command:misused("getopts LETTERS NAME [WORD]...") end
  local args = if #command.args > 2 then Commands.after(command.args, 2) else shell.args end
  local index = Number.number(shell:get("OPTIND") or "1") or 1
  if index == 1 and shell.letter > #(args[1] or "") then shell.letter = 2 end
  local word = args[index]
  if word == nil or word:find("^%-.") == nil or word == "--" then
    if word == "--" then shell:set("OPTIND", tostring(index + 1)) end
    shell:set(name, "?")
    shell.letter = 2
    return 1
  end
  local letter = word:sub(shell.letter, shell.letter)
  shell.letter = shell.letter + 1
  local quiet = letters:sub(1, 1) == ":"
  local at = letters:find(letter, 1, true)
  local function next_word()
    index = index + 1
    shell.letter = 2
  end
  shell.vars["OPTARG"] = nil
  if at == nil or letter == ":" then
    if shell.letter > #word then next_word() end
    if quiet then shell:set("OPTARG", letter) else command:say("no option -" .. letter) end
    shell:set(name, "?")
  elseif letters:sub(at + 1, at + 1) == ":" then
    local value: string? = word:sub(shell.letter)
    next_word()
    if value == "" then
      value = args[index]
      if value ~= nil then next_word() end
    end
    if value == nil then
      if quiet then
        shell:set("OPTARG", letter)
      else
        command:say("-" .. letter .. " takes a value")
      end
      shell:set(name, if quiet then ":" else "?" end)
    else
      shell:set("OPTARG", value)
      shell:set(name, letter)
    end
  else
    if shell.letter > #word then next_word() end
    shell:set(name, letter)
  end
  shell:set("OPTIND", tostring(index))
  return 0
end

local function set(shell: Shell, command: Command): integer
  local args = command.args
  if #args == 0 then
    for _, name in ipairs(sorted(shell.vars)) do
      local held = shell.vars[name]
      local value = if held ~= nil then held.value else nil end
      if value ~= nil then command.out:write(name .. "=" .. Syntax.quote(value) .. "\n") end
    end
    return 0
  end
  local i = 1
  while i <= #args do
    local word = Array.at(args, i)
    if word == "--" then
      shell.args = Commands.after(args, i)
      return 0
    end
    local sign, letters = word:match("^([-+])(.+)$")
    if sign == nil or letters == nil then
      shell.args = Commands.after(args, i - 1)
      return 0
    end
    for letter in letters:gmatch(".") do
      if letter == "o" then
        i = i + 1
        local name = args[i]
        if name == nil then
          for _, one in ipairs(sorted(OPTIONS)) do
            command.out:write(String.cut(one .. "               ", 16) .. (if shell.options[OPTIONS[one] or ""] == true then "on" else "off" end) .. "\n")
          end
          return 0
        end
        local option = OPTIONS[name]
        if option == nil then command:stop("no option " .. name, 2) end
        shell.options[option] = sign == "-"
      else
        if not String.contains("aefnuvxCbmh", letter) then
          command:stop("no option " .. sign .. letter, 2)
        end
        shell.options[letter] = sign == "-"
      end
    end
    i = i + 1
  end
  return 0
end

local function trap(shell: Shell, command: Command): integer
  local args = command.args
  if #args == 0 then
    for _, name in ipairs(sorted(shell.traps)) do
      command.out:write("trap -- " .. Syntax.quote(shell.traps[name] or "") .. " " .. name .. "\n")
    end
    return 0
  end
  local action = Array.at(args, 1)
  local from = 2
  if #args == 1 then action, from = "-", 1 end
  for i = from, #args do
    local name = Array.at(args, i):upper():gsub("^SIG", "")
    if name == "0" then name = "EXIT" end
    for known, number in pairs(SIGNALS) do
      if tostring(number) == name then name = known end
    end
    if name ~= "EXIT" and SIGNALS[name] == nil then command:stop("no signal " .. name) end
    if action == "-" then shell.traps[name] = nil else shell.traps[name] = action end
  end
  return 0
end

local function kill(shell: Shell, command: Command): integer
  local args: mut {string} = Commands.after(command.args, 0)
  local signal = 15
  local first = args[1]
  if first == "-l" then
    for _, name in ipairs(sorted(SIGNALS)) do
      command.out:write(tostring(SIGNALS[name]) .. ") SIG" .. name .. "\n")
    end
    return 0
  end
  if first ~= nil and first:sub(1, 1) == "-" and #first > 1 then
    table.remove(args, 1)
    local name = first:sub(2)
    if name == "s" or name == "n" then name = table.remove(args, 1) or "" end
    local number = SIGNALS[(name:upper():gsub("^SIG", ""))] or math.tointeger(tonumber(name))
    if number == nil then command:stop("no signal " .. name) end
    signal = number
  end
  if #args == 0 then command:misused("kill [-SIGNAL] JOB|PID...") end
  for _, word in ipairs(args) do
    local id = math.tointeger(tonumber((word:gsub("^%%", ""))))
    local job = if id ~= nil then shell.session.jobs[id] else nil end
    if id == nil then
      command:fail("`" .. word .. "` is no job and no process")
    elseif job ~= nil then
      if job.status ~= nil then
        command:fail(word .. ": No such process")
      elseif signal ~= 0 then
        for _, task in ipairs(job.tasks) do
          task:cancel()
        end
        job.task:cancel()
      end
    elseif word:sub(1, 1) == "%" then
      command:fail(word .. ": no such job")
    else
      local ok, _, errno = sys.kill(id, signal)
      if not ok then command:fail(word .. ": " .. sys.errno_message(errno)) end
    end
  end
  return command.status
end

local function cd(shell: Shell, command: Command): integer
  local options = command:options("LPe")
  local to = options.words[1] or shell:get("HOME") or "/"
  local shown = false
  if to == "-" then
    to = shell:get("OLDPWD") or ""
    if to == "" then command:stop("OLDPWD is not set") end
    shown = true
  end
  local path = normal(shell:place(to))
  local there, why = Fs.stat(path)
  if there == nil then command:stop(to .. ": " .. why.message) end
  if there.kind ~= "dir" then command:stop(to .. ": Not a directory") end
  shell:export("OLDPWD", shell.cwd)
  shell.cwd = path
  shell:export("PWD", path)
  if shown then command.out:write(path .. "\n") end
  return 0
end

local BUILTINS: {string: Shells.Builtin} = {
  [":"] = nothing, ["true"] = nothing,
  ["false"] = function(_: Shell, _: Command): integer return 1 end,
  ["."] = source, source = source,
  ["["] = test, ["[["] = test, test = test,
  ["break"] = leave_loop("break"), continue = leave_loop("continue"),
  export = declares(false), readonly = declares(true),
  read = read, getopts = getopts, set = set, trap = trap, kill = kill, cd = cd,
  pwd = function(shell: Shell, command: Command): integer
    command.out:write(shell.cwd .. "\n")
    return 0
  end,
  echo = function(_: Shell, command: Command): integer
    local args = command.args
    local ends, reads = "\n", false
    local from = 1
    while from <= #args and Array.at(args, from):find("^%-[neE]+$") ~= nil do
      local word = Array.at(args, from)
      if String.contains(word, "n") then ends = "" end
      reads = word:match(".*([eE])") == "e" or (reads and word:find("E", 1, true) == nil)
      from = from + 1
    end
    local text = table.concat(args, " ", from)
    if reads then
      local read_text = Syntax.unescape(text, true)
      text = read_text.text
      if read_text.ended then ends = "" end
    end
    command.out:write(text .. ends)
    return 0
  end,
  printf = function(_: Shell, command: Command): integer
    local format = command.args[1]
    local from = 2
    if format == "--" then
      format = command.args[2]
      from = 3
    end
    if format == nil then command:misused("printf FORMAT [VALUE]...") end
    local printed = Format.printf(format, Commands.after(command.args, from - 1))
    command.out:write(printed.text)
    for _, fault in ipairs(printed.faults) do
      command:fail(fault)
    end
    return command.status
  end,
  eval = function(shell: Shell, command: Command): integer
    return shell:source(table.concat(command.args, " "))
  end,
  exit = function(shell: Shell, command: Command): integer
    local word = command.args[1]
    Flow.leave(if word == nil then shell.status else whole(command, word) & 255 end)
  end,
  ["return"] = function(shell: Shell, command: Command): integer
    local word = command.args[1]
    shell.leaving = "return"
    shell.levels = if word == nil then shell.status else whole(command, word) & 255 end
    return shell.levels
  end,
  shift = function(shell: Shell, command: Command): integer
    local count = whole(command, command.args[1] or "1")
    if count < 0 or count > #shell.args then return 1 end
    shell.args = Commands.after(shell.args, count)
    return 0
  end,
  unset = function(shell: Shell, command: Command): integer
    local options = command:options("fv")
    for _, name in ipairs(options.words) do
      if options:has("f") or (shell.vars[name] == nil and not options:has("v")) then
        shell.functions[name] = nil
      else
        local held = shell.vars[name]
        if held ~= nil and held.fixed then command:stop(name .. " is read only") end
        shell.vars[name] = nil
      end
    end
    return 0
  end,
  ["local"] = function(shell: Shell, command: Command): integer
    local locals = shell.locals
    if locals == nil then command:stop("only a function has variables of its own") end
    for _, word in ipairs(command.args) do
      local name, value = pair_of(command, word)
      if locals[name] == nil then
        local held = shell.vars[name]
        if held == nil then locals[name] = false else locals[name] = held end
        shell.vars[name] = { value = nil, exported = held ~= nil and held.exported, fixed = false }
      end
      if value ~= nil then shell:set(name, value) end
    end
    return 0
  end,
  let = function(shell: Shell, command: Command): integer
    local last = 0
    for _, word in ipairs(command.args) do
      last = shell:sum(word)
    end
    return if last ~= 0 then 0 else 1 end
  end,
  alias = function(shell: Shell, command: Command): integer
    if #command.args == 0 then
      for _, name in ipairs(sorted(shell.aliases)) do
        command.out:write("alias " .. name .. "=" .. Syntax.quote(shell.aliases[name] or "") .. "\n")
      end
    end
    for _, word in ipairs(command.args) do
      local name, value = word:match("^([^=]+)=(.*)$")
      if name ~= nil and value ~= nil then
        shell.aliases[name] = value
      elseif shell.aliases[word] ~= nil then
        command.out:write("alias " .. word .. "=" .. Syntax.quote(shell.aliases[word] or "") .. "\n")
      else
        command:fail(word .. ": no such alias")
      end
    end
    return command.status
  end,
  unalias = function(shell: Shell, command: Command): integer
    local options = command:options("a")
    if options:has("a") then
      for _, name in ipairs(sorted(shell.aliases)) do
        shell.aliases[name] = nil
      end
    end
    for _, name in ipairs(options.words) do
      shell.aliases[name] = nil
    end
    return 0
  end,
  type = function(shell: Shell, command: Command): integer
    for _, name in ipairs(command.args) do
      local kind = kind_of(shell, name)
      if kind == nil then
        command:fail(name .. ": not found")
      else
        command.out:write(kind.what .. "\n")
      end
    end
    return command.status
  end,
  which = function(shell: Shell, command: Command): integer
    for _, name in ipairs(command.args) do
      local kind = kind_of(shell, name)
      if kind == nil then command.status = 1 else command.out:write(kind.path .. "\n") end
    end
    return command.status
  end,
  command = function(shell: Shell, command: Command): integer
    local options = command:options("vVp", nil, true)
    local words = options.words
    if #words == 0 then return 0 end
    if options:has("v") or options:has("V") then
      for _, name in ipairs(words) do
        local kind = kind_of(shell, name)
        if kind == nil then return 127 end
        command.out:write((if options:has("v") then kind.path else kind.what end) .. "\n")
      end
      return 0
    end
    return shell:invoke(words, true)
  end,
  builtin = function(shell: Shell, command: Command): integer
    if #command.args == 0 then return 0 end
    return shell:invoke(command.args, true)
  end,
  umask = function(_: Shell, command: Command): integer
    local word = command.args[1]
    if word == nil then
      local now = sys.umask(0)
      local _ = sys.umask(now)
      command.out:write(string.format("%04o\n", now))
      return 0
    end
    local mask = math.tointeger(tonumber(word, 8))
    if mask == nil then command:stop("`" .. word .. "` is no mask; write one in octal, as 022") end
    local _ = sys.umask(mask)
    return 0
  end,
  jobs = function(shell: Shell, command: Command): integer
    for id = 1, shell.session.made do
      local job = shell.session.jobs[id]
      if job ~= nil then
        local state = if job.status == nil then "Running" elseif job.status == 0 then "Done" else "Done(" .. tostring(job.status) .. ")" end
        command.out:write("[" .. tostring(id) .. "]  " .. Format.text(state, "-", 10, nil) .. " " .. job.text .. "\n")
        if job.status ~= nil then shell.session.jobs[id] = nil end
      end
    end
    return 0
  end,
  wait = function(shell: Shell, command: Command): integer
    local status = 0
    if #command.args == 0 then
      for id = 1, shell.session.made do
        local job = shell.session.jobs[id]
        if job ~= nil then
          local _ = wait_for(shell, job)
          shell.session.jobs[id] = nil
        end
      end
      return 0
    end
    for _, word in ipairs(command.args) do
      local job = job_of(shell, command, word)
      status = if job ~= nil then wait_for(shell, job) else 127 end
    end
    return status
  end,
  fg = function(shell: Shell, command: Command): integer
    local job = job_of(shell, command, command.args[1] or "%%")
    if job == nil then command:stop("no such job") end
    command.out:write(job.text .. "\n")
    command.out:flush()
    return wait_for(shell, job)
  end,
  bg = function(_: Shell, command: Command): integer
    command:stop("nothing is stopped here: jobs run until they end")
  end,
  hash = nothing,
  ulimit = function(_: Shell, command: Command): integer
    command.out:write("unlimited\n")
    return 0
  end,
  times = function(_: Shell, command: Command): integer
    local spent = cpu_ns() / 1e9
    command.out:write(string.format("0m%.3fs 0m0.000s\n0m0.000s 0m0.000s\n", spent))
    return 0
  end,
  history = function(shell: Shell, command: Command): integer
    for i, line in ipairs(shell.session.history) do
      command.out:write(string.format("%5d  %s\n", i, line))
    end
    return 0
  end,
  time = function(shell: Shell, command: Command): integer
    local wall, cpu = Clock.monotonic_ns(), cpu_ns()
    local options = command:options("p", nil, true)
    local status = if #options.words > 0 then shell:invoke(options.words) else 0 end
    command.out:flush()
    command.err:write(string.format("real\t%.3fs\nuser\t%.3fs\n", (Clock.monotonic_ns() - wall) / 1e9, (cpu_ns() - cpu) / 1e9))
    command.err:flush()
    return status
  end,
}

local record Builtins
  table: {string: Shells.Builtin}
  signals: {string: integer}
  normal: function(string): string
end

Builtins.table = BUILTINS
Builtins.signals = SIGNALS
Builtins.normal = normal

return Builtins
