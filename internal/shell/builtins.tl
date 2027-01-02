--- The commands that act on the shell itself.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Environment = require("internal.shell.environment")
local Failure = require("cosmic.failure")
local FileTree = require("internal.cosmic.file_tree")
local Flow = require("internal.shell.flow")
local Format = require("internal.shell.format")
local Fs = require("cosmic.fs")
local Line = require("internal.shell.line")
local Machine = require("internal.shell.machine")
local Mounts = require("internal.cosmic.mounts")
local ninep_address = require("internal.cosmic.ninep_address")
local type Net = require("cosmic.net")
local ninep_client = require("internal.cosmic.ninep_client")
local Number = require("internal.shell.arithmetic")
local Jobs = require("internal.shell.job")
local type Shells = require("internal.shell.shell")
local served_files = require("internal.cosmic.served_files")
local String = require("cosmic.string")
local programs = require("internal.cosmic.programs")
local Processes = require("internal.shell.processes")
local signals = require("internal.cosmic.signals")
local Syntax = require("internal.shell.syntax")
local Test = require("internal.shell.test")
local Unseen = require("internal.cosmic.unseen")
local volume_calls = require("internal.cosmic.volume_calls")
local sys = require("cosmic.sys")

local type Command = Commands.Command
local type Shell = Shells.Shell

local SIGNALS <const> = signals.numbers

--- What `trap` cannot do anything on, and says so.
local UNCAUGHT <const>: {string: boolean} = {
  KILL = true, STOP = true, USR1 = true, USR2 = true, CHLD = true, CONT = true, ALRM = true, WINCH = true,
}

--- What ends the shell where it has no `trap`.
local ENDS <const>: {string: boolean} = { HUP = true, INT = true, TERM = true }

--- What a job does with these is not to end.
local HARMLESS <const>: {string: boolean} = { STOP = true, CONT = true, CHLD = true, WINCH = true, TSTP = true, TTIN = true, TTOU = true }

local OPTIONS <const> = Line.names

--- The limits of `ulimit` that this system says: the letter, the unit in bytes or 1, and what it is of.
local LIMITS <const>: {{letter: string, of: string, resource: integer, unit: integer}} = {
  { letter = "c", of = "core file size (512-byte blocks)", resource = sys.RLIMIT_CORE, unit = 512 },
  { letter = "f", of = "file size (512-byte blocks)", resource = sys.RLIMIT_FSIZE, unit = 512 },
  { letter = "n", of = "open files", resource = sys.RLIMIT_NOFILE, unit = 1 },
  { letter = "t", of = "processor time (seconds)", resource = sys.RLIMIT_CPU, unit = 1 },
  { letter = "u", of = "processes", resource = sys.RLIMIT_NPROC, unit = 1 },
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
  local n = Number.decimal(text)
  if n == nil then command:stop("`" .. text .. "` is not a number", 2) end
  return n
end

--- The signal that `name` is, by its name or number, or nil. It has no name where this shell knows none for it.
local function signal_of(name: string): {number: integer, name?: string}?
  local upper = name:upper():gsub("^SIG", "")
  local named = SIGNALS[upper]
  if named ~= nil then return { number = named, name = upper } end
  local number = math.tointeger(tonumber(name))
  if number == nil then return nil end
  for known, one in pairs(SIGNALS) do
    if one == number then return { number = number, name = known } end
  end
  return { number = number, name = nil }
end

--- The file of commands that `name` is for `.`: one on `PATH`, or in the shell's directory.
local function sourced(shell: Shell, name: string): string
  if name:find("/", 1, true) ~= nil then return shell:place(name) end
  for _, dir in ipairs(String.split(shell:get("PATH") or "", ":")) do
    local path = shell:place((if dir == "" then "." else dir end) .. "/" .. name)
    local there, _ = Fs.stat(path)
    if there ~= nil and there.kind == "file" then return path end
  end
  return shell:place(name)
end

--- Splits `name=value`.
local function pair_of(command: Command, word: string): string, string?
  local name, value = word:match("^([%a_][%w_]*)=(.*)$")
  if name ~= nil then return name, value end
  if word:find("^[%a_][%w_]*$") == nil then
    command:stop("`" .. word .. "` is not a valid name", 2)
  end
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
  local text, why = Fs.read(sourced(shell, name))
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
    found = shell.session.find(name, shell:get("PATH") or "", shell.cwd, shell.names)
  end
  if found == nil then return nil end
  return { what = name .. " is " .. found, path = found }
end

local function job_of(shell: Shell, command: Command, word: string): Shells.Job?
  local id = math.tointeger(tonumber((word:gsub("^%%", "")))) or shell.session.last_job
  if id > Jobs.above then id = id - Jobs.above end
  if word:find("^%%?%d+$") == nil and word ~= "%%" and word ~= "%+" then
    command:stop("`" .. word .. "` is not a job", 2)
  end
  return shell.session.jobs[id]
end

local function wait_for(shell: Shell, job: Shells.Job): integer
  local ok, why = job.task:join()
  if ok == nil and shell.session.jobs[job.id] ~= nil and job.status == nil then
    if job.task:has_ended() then return 130 end
    Flow.give_up(why)
  end
  local signal = job.signal
  return if signal ~= nil then 128 + signal else job.status or 130 end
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
  local open = shell.fds[command:count(options, "u", 0)]
  local input = command.input
  if options:has("u") then
    local other = if open ~= nil then open.input else nil end
    if other == nil then command:stop("Bad file descriptor") end
    input = other
  end
  local raw = options:has("r")
  local mark = options.values["d"] or "\n"
  if mark == "" then mark = "\0" end
  -- What another command read ahead of the terminal was shown already.
  local terminal = if options:has("s") and open ~= nil and open.input == input and input.at > #input.held then open.fd else nil end
  local counted = options:has("n") or options:has("N")
  local held, unheld = Unseen.hold(terminal or -1, counted or mark:sub(1, 1) ~= "\n")
  if held == nil then Flow.give_up(unheld) end
  local _ <close> = held
  if prompt ~= nil then
    command.err:write(prompt)
    command.err:flush()
  end
  if held.before ~= nil then
    -- What is typed behind it stays in the terminal, for what runs next.
    input = Flow.input(function(): (string | false) | (nil, Failure)
      Flow.rest()
      return held:byte()
    end)
  end
  -- The last byte that was taken.
  local last = ""
  local line = ""
  local whole_line = true
  if counted then
    local count = command:count(options, if options:has("n") then "n" else "N" end, 1)
    while #line < count do
      local one = input:take(1)
      if one == "" then
        whole_line = line ~= ""
        last = ""
        break
      end
      last = one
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
      last = if ended then mark:sub(1, 1) else "" end
      -- A backslash joins the next line.
      local slashes = line:match("\\*$") or ""
      if raw or not ended or #slashes % 2 == 0 then break end
      line = line:sub(1, -2)
    end
  end
  -- A page gives a whole line, of which the rest may not come to the prompt, that shows it.
  if held.page ~= nil and last ~= "" and last ~= "\n" then input:upto("\n") end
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
  if letters == nil or name == nil then command:misused("name the letters and a variable") end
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
  -- To set it begins a word again, and this is in the midst of one.
  local letter_next = shell.letter
  shell:set("OPTIND", tostring(index))
  shell.letter = letter_next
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
        -- `b`, `m` and `h` change nothing here; `v` would, and is not made.
        if Line.letters[letter] ~= true and not String.contains("bmh", letter) then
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
    local word = Array.at(args, i)
    local signal = signal_of(word)
    local name = if word == "0" or word:upper() == "EXIT" then "EXIT" elseif signal ~= nil then signal.name else nil end
    if name == nil then
      command:stop("no signal " .. word)
    elseif UNCAUGHT[name] == true and action ~= "-" then
      command:fail("this shell cannot catch or ignore SIG" .. name .. "; it catches HUP, INT and TERM")
      continue
    end
    if action == "-" then shell.traps[name] = nil else shell.traps[name] = action end
  end
  return command.status
end

local function kill(shell: Shell, command: Command): integer
  local args: mut {string} = Commands.after(command.args, 0)
  local signal, called = 15, "TERM"
  local first = args[1]
  if first == "-l" and args[2] ~= nil then
    for i = 2, #args do
      local word = Array.at(args, i)
      -- A status over 128 is that of a program which a signal ended.
      local asked = math.tointeger(tonumber(word))
      local one = signal_of(if asked ~= nil and asked > 128 then tostring(asked - 128) else word end)
      local name = if one ~= nil then one.name else nil end
      if one == nil or name == nil then
        command:fail("no signal " .. word)
      else
        command.out:write((if asked ~= nil then name else tostring(one.number) end) .. "\n")
      end
    end
    return command.status
  end
  if first == "-l" then
    for _, name in ipairs(sorted(SIGNALS)) do
      command.out:write(tostring(SIGNALS[name]) .. ") SIG" .. name .. "\n")
    end
    return 0
  end
  if first ~= nil and first ~= "--" and first:sub(1, 1) == "-" and #first > 1 then
    table.remove(args, 1)
    local name = first:sub(2)
    if name == "s" or name == "n" then name = table.remove(args, 1) or "" end
    local one = signal_of(name)
    if one == nil then command:stop("no signal " .. name) end
    signal, called = one.number, one.name or name
  end
  if args[1] == "--" then table.remove(args, 1) end
  if #args == 0 then command:misused("name a job or a process") end
  for _, word in ipairs(args) do
    local id = math.tointeger(tonumber((word:gsub("^%%", ""))))
    -- `%2` is a job, and so is the number that `$!` gave.
    local place = if id == nil then nil elseif id > Jobs.above then id - Jobs.above elseif word:sub(1, 1) == "%" then id else nil end
    local job = if place ~= nil then shell.session.jobs[place] else nil end
    if id == nil then
      command:fail("`" .. word .. "` is not a job or process")
    elseif job ~= nil then
      if job.status ~= nil then
        command:fail(word .. ": No such process")
      elseif HARMLESS[called] == true then
        command:fail(word .. ": a job here takes only the signals that end it, not SIG" .. called)
      elseif signal ~= 0 then
        shell:end_job(job, signal)
      end
    elseif word:sub(1, 1) == "%" then
      command:fail(word .. ": no such job")
    elseif id == shell.pid and (id > Jobs.above or called == "PIPE" or Machine.in_wasm()) and signal ~= 0 then
      -- A shell in this process, which a signal cannot be sent to: it does what the signal would.
      local target = shell.origin or shell
      if HARMLESS[called] == true or (called == "TERM" and target.interactive) then continue end
      if target.traps[called] == nil then
        target.killed = 128 + signal
        Flow.leave(128 + signal)
      end
      target.caught[#target.caught + 1] = called
    elseif id > Jobs.above then
      if id ~= shell.pid then command:fail(word .. ": No such process") end
    else
      local ok, why = Processes.signal(command, id, signal)
      if ok == nil then
        if why.errno == sys.EINTR then Flow.give_up(why) end
        command:fail(word .. ": " .. (if why.errno ~= 0 then sys.errno_message(why.errno) else why.message end))
      end
      if ok ~= nil and (id == shell.pid or id == 0) and signal ~= 0 then
        -- What a signal does to a process is done by when `kill` returns. One that ends it ends this wait.
        local ends = ENDS[called] == true and (shell.origin or shell).traps[called] == nil and not (called == "TERM" and (shell.origin or shell).interactive)
        local slept, late = Clock.sleep(if ends then 1000000000 else 10000000 end)
        if slept == nil then Flow.give_up(late) end
      end
    end
  end
  return command.status
end

--- `path` with no link in it, or as it is where it cannot be known.
local function real(path: string): string
  local at, _ = sys.realpath(path)
  return Environment.shown(at or path)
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
  local path = normal(shell:whole(to))
  if options:has("P") then path = real(shell:place(to)) end
  local there, why = Fs.stat(shell:place(path))
  if there == nil then command:stop(to .. ": " .. why.message) end
  if there.kind ~= "dir" then command:stop(to .. ": Not a directory") end
  shell:export("OLDPWD", shell.cwd)
  shell.cwd = path
  shell:export("PWD", path)
  if shown then command.out:write(path .. "\n") end
  return 0
end

--- Ends the command if `errno` says that it was stopped while the program that serves a directory had not answered.
local function heed(errno: integer, why: string)
  if errno == sys.EINTR then Flow.give_up(Failure.of_errno(errno, why)) end
end

--- Gives `shell` the mounts `names`. If its directory is not there any more, it is in the root. A directory whose server does not
--- answer stays its directory. If `new` is given, a mount was just made there: a shell in that directory stays, and the server is
--- not asked.
local function rename(shell: Shell, names: Environment.Names, new?: string)
  shell.names = names
  if shell.cwd == new then return end
  local there, why, errno = sys.stat(shell:place(shell.cwd))
  if there == nil then
    heed(errno, why)
    if errno ~= sys.ENOENT and errno ~= sys.ENOTDIR then return end
  elseif there.kind == "dir" then
    return
  end
  shell.cwd = "/"
  shell:export("PWD", "/")
end

local function bind(shell: Shell, command: Command): integer
  local options = command:options("abc")
  local from, to = options.words[1], options.words[2]
  local before, after = options:has("b"), options:has("a")
  if from == nil or to == nil or #options.words > 2 or (before and after) then
    command:misused("name a directory, and the path where it is to be too")
  end
  local order: volume_calls.Order? = if before then "before" elseif after then "after" else nil end
  local names = volume_calls.copy_names(shell.names)
  local done, why, errno = volume_calls.bind(shell:place(from), normal(shell:whole(to)), names, order, options:has("c"))
  if not done then
    heed(errno, why)
    command:stop(from .. " at " .. to .. ": " .. why)
  end
  rename(shell, names)
  return 0
end

--- How long `mount` waits for the program that serves the files to answer.
local MOUNT_NS <const> = Clock.seconds(30)

--- Mounts the files that a program serves, as [`Directory.mount`] does, but for the shell and in place of what is mounted there.
--- It fails if that program does not answer. With `-l` it does not ask, and each program connects at its first use of a file.
local function mount(shell: Shell, command: Command): integer
  local options = command:options("l")
  local from, to, part = options.words[1], options.words[2], options.words[3]
  if from == nil or to == nil or #options.words > 3 then
    command:misused("name the program that serves the files, and the path where they are to be")
  end
  for name in (part or ""):gmatch("[^/]+") do
    if not FileTree.is_name(name) then
      command:stop(part! .. ": `" .. name .. "` cannot be a name in a part")
    end
  end
  -- A part that is empty by mistake must not be the whole.
  if part ~= nil and part:find("[^/]") == nil then command:stop("the part is empty") end
  local address: Net.Address | string = from
  if from:match("^%a[%w+.-]*://") ~= nil then
    local trouble = ninep_address.trouble(from)
    if trouble ~= nil then command:stop(from .. ": " .. trouble) end
  else
    -- As services print their addresses.
    local path = from:match("^unix:(.+)") or from
    address = { kind = "unix", path = Mounts.first_name(shell:place(path)) }
  end
  local alone = false
  if not shell.beginning and not options:has("l") then
    -- A connection of its own, as nothing ends that of the files with the shell.
    local asked = ninep_client.new(address, 0, part)
    local reached, unreached = ninep_client.reach(asked, MOUNT_NS, from)
    alone = ninep_client.is_file(asked)
    ninep_client.hang_up(asked)
    if reached == nil then
      if unreached.kind == "cancelled" then Flow.give_up(unreached) end
      if unreached.errno == sys.ECONNREFUSED and not (address is string) and address.path ~= nil then
        local socket, missing, errno = sys.stat(Mounts.first(address.path!))
        if socket == nil and errno == sys.ENOENT then command:stop(from .. ": " .. missing) end
        command:stop(from .. ": no program serves files there now")
      end
      command:stop(tostring(unreached))
    end
  end
  local names = volume_calls.copy_names(shell.names)
  local at = normal(shell:whole(to))
  local done, why, errno = volume_calls.mount_over(served_files.away(address, 0, part, alone), at, names)
  if not done then
    heed(errno, why)
    command:stop(from .. " at " .. to .. ": " .. why)
  end
  rename(shell, names, at)
  return 0
end

local function unmount(shell: Shell, command: Command): integer
  local options = command:options("")
  local path = options.words[1]
  if path == nil or #options.words > 1 then command:misused("name the path of a mount") end
  local names = volume_calls.copy_names(shell.names)
  local done, why = volume_calls.unmount_at(normal(shell:whole(path)), names)
  if not done then command:stop(path .. ": " .. why) end
  rename(shell, names)
  return 0
end

--- What is at one path: more than one for a union, in the order in which a name is looked for.
local record Names
  path: string
  those: mut {programs.Bound}
end

--- Returns what follows the directory `above` in `path`: "" for itself, or a text that begins with "/". nil if it is not in it.
local function below(path: string, above: string): string?
  if above == "/" then return if path == "/" then "" else path end end
  if path == above then return "" end
  return if String.starts_with(path, above .. "/") then path:sub(#above + 1) else nil end
end

--- Returns the path of `one` in the directory `of`, as [`below`] does, where both have the same files.
local function part_below(one: programs.Bound, of: programs.Bound): string?
  if one.kind ~= of.kind or one.snapshot ~= of.snapshot or one.kind == "empty" then return nil end
  if one.kind == "system" then return below(one.from, of.from) end
  return if one.from == of.from then below("/" .. (one.part or ""), "/" .. (of.part or "")) else nil end
end

--- The mounts of a shell as the commands that make them.
local class Listing
  command: Command
  --- The paths with something else than the system has there, each after those that it can need.
  all: {Names}
  --- Those of them that the lines do not make whole.
  unmade: mut {integer: boolean}

  --- Whether the lines before those of the path `at` leave only what `from` made at `name`, 0 for what the system has there. What
  --- is mounted in the directory `name` goes with it, so the path `at` must have the same.
  function leads(self, name: string, from: integer, at: integer): boolean
    local depth = if from == 0 then 0 else #self.all[from]!.path end
    for i = 1, at - 1 do
      local path = self.all[i]!.path
      if i ~= from and #path >= depth and below(name, path) ~= nil then return false end
      local inner = below(path, name)
      if inner == nil or inner == "" then continue end
      local carried = false
      for _, other in ipairs(self.all) do
        if other.path == self.all[at]!.path .. inner then carried = true end
      end
      if not carried then return false end
    end
    return true
  end

  --- Returns a path that has `those`, and nothing else, once the lines before those of the path `at` are done. nil if none is known.
  function source(self, those: {programs.Bound}, at: integer): string?
    local first = those[1]!
    if #those == 1 and first.kind == "system" and self:leads(first.from, 0, at) then
      return first.from
    end
    for i = 1, at - 1 do
      local other = self.all[i]!
      if #other.those ~= #those or self.unmade[i] == true then continue end
      local rest = part_below(first, other.those[1]!)
      if rest == nil or (#those > 1 and rest ~= "") then continue end
      local same = true
      for j, one in ipairs(those) do
        if part_below(one, other.those[j]!) ~= rest then same = false end
      end
      local name = if other.path == "/" and rest ~= "" then rest else other.path .. rest end
      if same and self:leads(name, i, at) then return name end
    end
    return nil
  end

  --- Prints that the path `at` has `one`, which no line makes.
  function tell(self, one: programs.Bound, at: integer)
    local part = if one.part ~= nil then " " .. Syntax.quote(one.part!) else "" end
    local has = if one.kind == "empty" then "nothing" else Syntax.quote(one.from) .. part end
    -- A name can have more than one line.
    local text = (Syntax.quote(self.all[at]!.path) .. " has " .. has):gsub("\n", "\n# ")
    self.command.out:write("# " .. text .. "\n")
    self.unmade[at] = true
  end

  --- Prints the line for `one` at the path `at`: in place of what is there if `order` is "", and else before or after it. `begun` says
  --- that a line before this changed what is there, so that nothing in it has its name any more.
  function add(self, one: programs.Bound, at: integer, order: string, begun: boolean)
    local path = self.all[at]!.path
    local name = self:source({ one }, at)
    if name == path and order == "" then return end
    if name ~= nil and not (begun and below(name, path) ~= nil) then
      local flags = if order == "" then "" else "-" .. order .. (if one.creates then "c " else " " end) end
      self.command.out:write("bind " .. flags .. Syntax.quote(name) .. " " .. Syntax.quote(path) .. "\n")
    elseif order == "" and one.kind == "served" and not String.ends_with(one.from, "/") and
        (one.from:byte(1) ~= 47 or self:leads(one.from, 0, at)) then
      local part = if one.part ~= nil then " " .. Syntax.quote(one.part!) else "" end
      self.command.out:write("mount " .. Syntax.quote(one.from) .. " " .. Syntax.quote(path) .. part .. "\n")
    else
      self:tell(one, at)
    end
  end

  --- Prints the lines for the path `at`.
  function add_all(self, at: integer)
    local path, those = self.all[at]!.path, self.all[at]!.those
    -- The one that the others go before and after: the directory itself, one that only `mount` can make, or one that takes new
    -- names, as the first always does.
    local own, rank = 1, 0
    for i, one in ipairs(those) do
      local worth = if one.kind == "system" and one.from == path then 3
        elseif one.kind == "served" and self:source({ one }, at) == nil then 2
        elseif one.creates then 1 else 0 end
      if worth > rank then own, rank = i, worth end
    end
    if rank < 3 then
      -- What takes the place of a path takes away what the lines before have in it.
      for i = 1, at - 1 do
        if below(self.all[i]!.path, path) ~= nil then
          for _, one in ipairs(those) do
            self:tell(one, at)
          end
          return
        end
      end
      local name = if #those > 1 then self:source(those, at) else nil end
      if name ~= nil then
        self.command.out:write("bind " .. Syntax.quote(name) .. " " .. Syntax.quote(path) .. "\n")
        return
      end
      self:add(those[own]!, at, "", false)
    end
    local begun = rank < 3
    for i = own - 1, 1, -1 do
      self:add(those[i]!, at, "b", begun)
      begun = true
    end
    for i = own + 1, #those do
      self:add(those[i]!, at, "a", begun)
      begun = true
    end
  end
end

--- Prints the mounts of `shell` as the commands that make them in a shell that has none. What has no command is in a comment.
local function ns(shell: Shell, command: Command): integer
  local options = command:options("")
  if #options.words > 0 then command:misused("it takes no words") end
  local mounted = Mounts.now
  if mounted == nil then return 0 end
  local handed = mounted.handed(shell:place("/"))
  if handed.refused ~= nil then command:stop(handed.refused!) end
  local bound = programs.bound(handed.text)
  -- A directory that is the root is bound last, with all that is in it: what the other lines need is not in it.
  local root = "/"
  for _, one in ipairs(bound) do
    if one.path == "/" and one.kind == "system" and (root == "/" or one.creates) then
      root = one.from
    end
  end
  local all: mut {Names} = {}
  for _, one in ipairs(bound) do
    local path = if root == "/" then one.path elseif one.path == "/" then root else root .. one.path end
    local last = all[#all]
    if last == nil or last.path ~= path then
      last = { path = path, those = {} }
      all[#all + 1] = last
    end
    last.those[#last.those + 1] = one
  end
  for i = #all, 1, -1 do
    local those = all[i]!.those
    if #those == 1 and those[1]!.kind == "system" and those[1]!.from == all[i]!.path then
      table.remove(all, i)
    end
  end
  local listing: Listing = { command = command, all = all, unmade = {} }
  for at in ipairs(all) do
    listing:add_all(at)
  end
  if root ~= "/" then command.out:write("bind " .. Syntax.quote(root) .. " /\n") end
  return 0
end

local function limits(shell: Shell, command: Command): integer
  local options = command:options("HSacfntu")
  local asked = 0
  for _, one in ipairs(LIMITS) do
    local all = options:has("a")
    -- With no letter it is the size of files, as it always was.
    if not all and not options:has(one.letter) and not (one.letter == "f" and #command.args == #options.words) then
      continue
    end
    asked = asked + 1
    local given, why = sys.getrlimit(one.resource)
    if given == nil then command:stop(why) end
    local now = shell.limits[one.letter] or given
    local word = options.words[1]
    if word == nil or all then
      local value = if options:has("H") then now.hard else now.soft end
      local text = if value < 0 or value == math.maxinteger then "unlimited" else tostring(value // one.unit) end
      command.out:write((if all then String.cut(one.of .. string.rep(" ", 36), 36) else "" end) .. text .. "\n")
      continue
    end
    local wanted = if word == "unlimited" then math.maxinteger elseif word == "hard" then now.hard elseif word == "soft" then now.soft else whole(command, word) * one.unit end
    -- With neither letter it sets both.
    local soft = if options:has("H") and not options:has("S") then now.soft else wanted end
    local hard = if options:has("S") and not options:has("H") then now.hard else wanted end
    if shell.main then
      local ok, trouble = sys.setrlimit(one.resource, soft, hard)
      if not ok then command:stop(trouble) end
      continue
    end
    if soft > hard then command:stop("the soft limit cannot be above the hard one") end
    if hard > now.hard then
      command:stop("only the first shell raises a hard limit, and only for root")
    end
    shell.limits[one.letter] = { soft = soft, hard = hard }
  end
  if asked == 0 then command:misused("name a limit") end
  return 0
end

local BUILTINS: {string: Shells.Builtin} = {
  [":"] = nothing, ["true"] = nothing,
  ["false"] = function(_: Shell, _: Command): integer return 1 end,
  ["."] = source, source = source,
  ["["] = test, test = test,
  ["break"] = leave_loop("break"), continue = leave_loop("continue"),
  export = declares(false), readonly = declares(true),
  read = read, getopts = getopts, set = set, trap = trap, kill = kill, cd = cd, bind = bind, mount = mount, unmount = unmount, ns = ns,
  pwd = function(shell: Shell, command: Command): integer
    local options = command:options("LP")
    command.out:write((if options:has("P") then real(shell:place(shell.cwd)) else shell.cwd end) .. "\n")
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
    if format == nil then command:misused("give a format") end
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
        if name == "OPTIND" then shell.letter = 2 end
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
  umask = function(shell: Shell, command: Command): integer
    local word = command.args[1]
    if word == nil then
      command.out:write(string.format("%04o\n", shell.mask))
      return 0
    end
    local mask = math.tointeger(tonumber(word, 8))
    if mask == nil or mask < 0 or mask > 511 then
      command:stop("`" .. word .. "` is not a valid mask; write one in octal, such as 022")
    end
    -- The core there keeps one, but no program that this one starts is given it.
    if Machine.in_wasm() then
      command:stop("this system has no mask: `chmod` sets the mode of a file")
    end
    shell.mask = mask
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
  ulimit = limits,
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
  --- What follows the name on a line, of the commands that take options or words.
  usages: {string: string}
  normal: function(string): string
end

Builtins.table = BUILTINS
Builtins.signals = SIGNALS
Builtins.usages = {
  ["."] = "FILE [WORD]...", source = "FILE [WORD]...", export = "[NAME[=VALUE]]...", readonly = "[NAME[=VALUE]]...",
  read = "[-rs] [-p PROMPT] [-d END] [-n COUNT] [-N COUNT] [-t SECONDS] [-u FD] [NAME]...", getopts = "LETTERS NAME [WORD]...",
  kill = "[-SIGNAL] JOB|PID...", cd = "[-L | -P] [DIRECTORY | -]", pwd = "[-L | -P]", bind = "[-b | -a] [-c] SOURCE TARGET",
  mount = "[-l] ADDRESS PATH [PART]", unmount = "PATH", ns = "", ulimit = "[-H | -S] [-a | -c | -f | -n | -t | -u] [LIMIT]",
  printf = "FORMAT [VALUE]...", unset = "[-f | -v] NAME...", unalias = "-a | NAME...", command = "[-v | -V] COMMAND [WORD]...",
  time = "[-p] COMMAND [WORD]...",
}
Builtins.normal = normal

return Builtins
