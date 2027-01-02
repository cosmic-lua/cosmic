--- A shell: its variables, its descriptors, and what each command of [`internal.shell.syntax`] does. A pipeline's commands
--- run beside one another as tasks of the [`Poll.run`] it is used in. A command is one of the shell's own, whose tables it is
--- given, or a program that `launch` starts.

local Arithmetic = require("internal.shell.arithmetic")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Environment = require("internal.shell.environment")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Jobs = require("internal.shell.job")
local Line = require("internal.shell.line")
local Pattern = require("internal.shell.pattern")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local Regex = require("cosmic.regex")
local String = require("cosmic.string")
local Syntax = require("internal.shell.syntax")
local Test = require("internal.shell.test")
local sys = require("cosmic.sys")

local record Variable
  mut value?: string
  mut exported: boolean
  mut fixed: boolean
end

--- Commands that run beside the shell (`&`).
local record Job
  id: integer
  text: string
  task: Poll.Task
  tasks: mut {Poll.Task}
  mut status?: integer
  --- The signal that `kill` ended it with.
  mut signal?: integer
end

--- The descriptor that a stage of a pipeline writes a pipe by, and the one that the next reads it by.
local record Ends
  writes: integer
  reads: integer
end

--- A program to start.
local record Launch
  argv: {string}
  cwd: string
  --- The mounts it starts with; nil for those of this program.
  names?: Environment.Names
  env: {string: string}
  streams: {integer: Flow.Open}
  --- Whether it is a job's, which is beside the terminal.
  beside: boolean
  --- What `ulimit` holds it to, by the letter of each.
  limits: {string: sys.Limits}
  --- Whether the shell has nothing to do after it, and so ends with it.
  last: boolean
  --- If the program may take the shell's place, what readies the process for
  --- it ([`Session.yields`]).
  yields?: function()
end

--- What the shells of one session share.
local record Session
  --- Starts a program and waits for it: its status, or nil where there is none of that name.
  launch: function(Launch): integer?
  --- Where a program of that name is, or nil.
  find: function(name: string, path: string, cwd: string, names?: Environment.Names): string?
  --- What follows the name of each command of the shell itself on a line.
  usages: {string: string}
  --- Whether files are marked as programs.
  marked: boolean
  --- Whether `name`, typed with no words after it, is the page's: its `install` keeps the page, and a file's needs words.
  alone: function(name: string): boolean
  --- How many shells of their own there have been in this process.
  mut shells: integer
  --- The process's `umask`, as it was last set.
  mut mask: integer
  jobs: mut {integer: Job}
  mut last_job: integer
  --- How many jobs there have been.
  mut made: integer
  began: integer
  --- What was typed.
  history: mut {string}
  --- How many jobs have ended, and the number of each of the last ones by its turn.
  mut over: integer
  ends: mut {integer: integer}
  --- Whether a signal ends the shell.
  mut ended: boolean
  --- Whether a signal or Ctrl-C has come to end what runs in the foreground, also where nothing did.
  mut interrupted: boolean
  --- Readies this process to become a program, just before it does: its signals end it again. Nil if the process is more
  --- than the shell, so that no program may take its place.
  mut yields?: function()
  --- Hears that a job began or ended.
  mut changed?: function()
end

--- The commands whose words `name=value` are assignments, whose values are not cut.
local DECLARES <const>: {string: boolean} = { export = true, readonly = true, ["local"] = true }

--- One word being made: its pieces, and which of them were quoted.
local record Field
  text: mut {string}
  quoted: mut {boolean}
  mut wild: boolean
end

--- The text of `field` with its quoted pieces as `escape` gives them.
local function escaped(field: Field?, escape: function(string): string): string
  if field == nil then return "" end
  local out: mut {string} = {}
  for i, text in ipairs(field.text) do
    local piece = if field.quoted[i] == true then escape(text) else text end
    out[#out + 1] = piece
  end
  return table.concat(out)
end

local class Fields
  done: mut {Field}
  mut now?: Field
  split: boolean

  function add(self, text: string, quoted: boolean)
    local now = self.now
    if now == nil then
      if text == "" and not quoted then return end
      now = { text = {}, quoted = {}, wild = false }
      self.now = now
    end
    now.text[#now.text + 1] = text
    now.quoted[#now.quoted + 1] = quoted
    if not quoted and text:find("[*?%[]") ~= nil then now.wild = true end
  end

  function cut(self)
    local now = self.now
    if now ~= nil then
      self.done[#self.done + 1] = now
      self.now = nil
    end
  end

  --- Adds what an expansion gave, cut into words at the characters of `ifs`.
  function spread(self, text: string, ifs: string)
    if not self.split or ifs == "" then
      self:add(text, false)
      return
    end
    local blank = ifs:gsub("[^ \t\n]", "")
    local at = 1
    while at <= #text do
      local stop = at
      while stop <= #text and not String.contains(ifs, text:sub(stop, stop)) do stop = stop + 1 end
      if stop > at then self:add(text:sub(at, stop - 1), false) end
      if stop > #text then return end
      -- Blanks around one other mark are one mark with it.
      local marks = 0
      while stop <= #text do
        local ch = text:sub(stop, stop)
        if not String.contains(ifs, ch) then break end
        if not String.contains(blank, ch) then
          if marks > 0 then break end
          marks = marks + 1
          if self.now == nil then self:add("", true) end
        end
        stop = stop + 1
      end
      self:cut()
      at = stop
    end
  end
end

local function closed_descriptor(): nil, Failure
  return nil, Failure.new("Bad file descriptor")
end

--- What a command was, for `jobs`.
local function shown(node: Syntax.Node): string
  local words: mut {string} = {}
  if node.kind == "simple" then
    for _, word in ipairs(node.words) do
      local text: mut {string} = {}
      for _, part in ipairs(word) do
        text[#text + 1] = if part.kind == "text" then part.text elseif part.kind == "param" then "$" .. part.name else "$(...)" end
      end
      local whole = table.concat(text)
      -- In quotes again where it needs them, after the `=` of `NAME=value`, so that a password of several words still reads as one.
      local before, value = whole:match("^([%w_-]+=)(.*)$")
      local rest = value or whole
      words[#words + 1] = (before or "") .. (if whole == "" or rest:find("[%s'\"]") ~= nil then Syntax.quote(rest) else rest end)
    end
    return table.concat(words, " ")
  end
  if node.kind == "pipeline" then
    for _, stage in ipairs(node.stages) do
      words[#words + 1] = shown(stage)
    end
    return table.concat(words, " | ")
  end
  return "(" .. node.kind .. ")"
end

local class Shell is Environment.Variables
  session: Session
  --- The commands that act on the shell itself, and those that do not.
  builtins: {string: Builtin}
  --- The first of these, of each `sh` that a command starts.
  commands: {string: Builtin}
  applet: function(string): Commands.Applet?
  mut vars: mut {string: Variable}
  mut functions: mut {string: Syntax.Node}
  aliases: mut {string: string}
  --- Letters of `set`, each true where it is on; "pipefail" and "nowords" by their names.
  mut options: mut {string: boolean}
  mut args: {string}
  mut name: string
  mut cwd: string
  --- Its mounts, once it has changed them. Nothing changes these: `bind` and `unmount` put a changed copy in their place, so a
  --- part of the shell keeps what it began with.
  mut names?: Environment.Names
  --- Whether it takes its first mounts from a file ([`./internal/shell/namespace.tl`]), whose servers need not answer then.
  mut beginning: boolean
  mut status: integer
  --- What each descriptor is open to, held once for each.
  mut fds: mut {integer: Flow.Open}
  --- `$$` and `$PPID`.
  pid: integer
  parent: integer
  --- Its `umask`.
  mut mask: integer
  --- The limits that `ulimit` set in it, by the letter of each, for the programs it starts. The first shell's are the
  --- process's own.
  limits: mut {string: sys.Limits}
  --- The shell that this is a part of, as `( )` is; nil for one that is whole.
  origin?: Shell
  --- The status of a whole shell of this process that `kill $$` ended.
  mut killed?: integer
  --- Whether it runs its `trap ... EXIT`, which nothing cuts short.
  mut closing: boolean
  --- Whether it is a job, or a part of one, which goes on where the shell that made it was ended.
  mut apart: boolean
  --- The names of signals that came and have a `trap`, which runs once the command under way has ended.
  caught: mut {string}
  --- Whether it is the first of the session, which signals are for.
  main: boolean
  --- Whether it runs beside the terminal, as a job or in one.
  beside_terminal: boolean
  traps: mut {string: string}
  --- The tasks that Ctrl-C ends with this one.
  tasks: mut {Poll.Task}
  --- What the commands on the way out leave: "break", "continue" or "return", and how many loops.
  mut leaving?: string
  mut levels: integer
  mut loops: integer
  mut calls: integer
  --- Above 0 where a failure is a test, which `set -e` lets pass.
  mut tested: integer
  --- Whether the shell ends with what it is about to run. What runs a part takes it back, and gives it to its own last part.
  mut last: boolean
  mut captured?: integer
  mut line: integer
  --- Where in a word of joined options `getopts` is.
  mut letter: integer
  interactive: boolean
  --- The variables that a function made its own, for its end.
  mut locals?: mut {string: Variable | false}

  type Builtin = function(Shell, Commands.Command): integer

  function directory(self): string
    return self.cwd
  end

  --- A variable's value, the shell's own too, or nil where it is not set.
  function get(self, name: string): string?
    local held = self.vars[name]
    if held ~= nil then return held.value end
    if name == "RANDOM" then return tostring(string.unpack("<I2", Rand.entropy(2)!) & 32767) end
    if name == "SECONDS" then
      return tostring((Clock.monotonic_ns() - self.session.began) // 1000000000)
    end
    if name == "LINENO" then return tostring(self.line) end
    if name == "PPID" then return tostring(self.parent) end
    return nil
  end

  function set(self, name: string, value: string)
    -- `getopts` begins a word again where its place is set.
    if name == "OPTIND" then self.letter = 2 end
    local held = self.vars[name]
    if held == nil then
      self.vars[name] = { value = value, exported = self.options["a"] == true, fixed = false }
    else
      if held.fixed then Flow.leave(2, name .. ": is read only") end
      held.value = value
    end
  end

  function export(self, name: string, value?: string)
    if value ~= nil then self:set(name, value) end
    local held = self.vars[name]
    if held == nil then
      self.vars[name] = { value = nil, exported = true, fixed = false }
    else
      held.exported = true
    end
  end

  function environment(self): mut {string: string}
    local out: mut {string: string} = {}
    for name, held in pairs(self.vars) do
      local value = held.value
      if held.exported and value ~= nil then out[name] = value end
    end
    return out
  end

  function descriptor(self, fd: integer): Flow.Open?
    return self.fds[fd]
  end

  --- What a write to `fd` goes to; one that is closed or cannot be written refuses it.
  function writes(self, fd: integer): Flow.Output
    local open = self.fds[fd]
    local output = if open ~= nil then open.output else nil end
    if output ~= nil then return output end
    return Flow.output(function(_: string): (true) | (nil, Failure)
      return closed_descriptor()
    end)
  end

  function reads(self): Flow.Input
    local open = self.fds[0]
    local input = if open ~= nil then open.input else nil end
    return input or Flow.input(function(): (string | false) | (nil, Failure)
      return closed_descriptor()
    end)
  end

  function say(self, text: string)
    self:writes(1):flush()
    local err = self:writes(2)
    err:write(self.name .. ": " .. text .. "\n")
    err:flush()
  end

  --- `$1`, `$@` and the like, or a variable; nil where it is not set.
  function parameter(self, name: string): string?
    if name:find("^%d+$") ~= nil then
      local n = math.tointeger(tonumber(name)) or 0
      return if n == 0 then self.name else self.args[n] end
    end
    if name == "?" then return tostring(self.status) end
    if name == "#" then return tostring(#self.args) end
    if name == "$" then return tostring(self.pid) end
    if name == "!" then
      return if self.session.last_job == 0 then nil else tostring(Jobs.above + self.session.last_job) end
    end
    if name == "@" or name == "*" then
      if #self.args == 0 then return nil end
      return table.concat(self.args, if name == "*" then (self:get("IFS") or " "):sub(1, 1) else " " end)
    end
    if name == "-" then
      local on: mut {string} = {}
      for letter in pairs(self.options) do
        if #letter == 1 and self.options[letter] == true then on[#on + 1] = letter end
      end
      table.sort(on)
      return table.concat(on) .. (if self.interactive then "i" else "" end)
    end
    return self:get(name)
  end

  function sum(self, text: string): integer
    local value, why = Arithmetic.value(text, {
      get = function(name: string): string
        local held = self:get(name)
        if held == nil and self.options["u"] == true then Flow.leave(2, name .. ": is not set") end
        return held or ""
      end,
      set = function(name: string, new: string) self:set(name, new) end,
    })
    if value == nil then Flow.leave(2, "arithmetic: " .. why.message) end
    return value
  end

  --- Runs `body`, which the commands of a command are in. A task of its own begins with a new stack, so commands may stand
  --- in one another deeper than one stack takes.
  function deeper(self, body: function())
    if self.calls > 2000 then Flow.leave(2, "commands are nested too deep") end
    self.calls = self.calls + 1
    if self.calls % 12 ~= 0 then
      local ok, trouble = pcall(body)
      self.calls = self.calls - 1
      if not ok then error(trouble, 0) end
      return
    end
    local raised: Flow.Quit? = nil
    local task = Flow.spawn(body, function(by: Flow.Quit) raised = by end)
    self.tasks[#self.tasks + 1] = task
    local ok, why = task:join()
    self.tasks[#self.tasks] = nil
    self.calls = self.calls - 1
    if raised ~= nil then error(raised, 0) end
    if ok == nil then
      task:cancel()
      Flow.give_up(why)
    end
  end

  --- What the commands of `body` print, without the new lines at its end.
  function capture(self, body: Syntax.List): string
    local parts: mut {string} = {}
    local open = Flow.writer(Flow.output(function(text: string): (true) | (nil, Failure)
      parts[#parts + 1] = text
      return true
    end))
    self:writes(1):flush()
    local inner = self:fork({ [1] = open })
    self:deeper(function()
      self.status = inner:finish(function(): integer return inner:run(body) end)
    end)
    self.captured = self.status
    return (table.concat(parts):gsub("\n+$", ""))
  end

  --- Where `${name:from:count}` begins and ends in what has `all` characters or words.
  function range(self, operand: Syntax.Word, all: integer): integer, integer
    local text = self:text(operand)
    local depth = 0
    local cut = #text + 1
    for i = 1, #text do
      local ch = text:sub(i, i)
      if ch == "(" or ch == "?" then
        depth = depth + 1
      elseif ch == ")" then
        depth = depth - 1
      elseif ch == ":" then
        if depth == 0 then
          cut = i
          break
        end
        depth = depth - 1
      end
    end
    local from = self:sum(text:sub(1, cut - 1))
    if from < 0 then from = math.max(0, all + from) end
    from = math.min(from, all)
    local to = all
    if cut <= #text then
      local count = self:sum(text:sub(cut + 1))
      to = if count < 0 then all + count else math.min(all, from + count) end
    end
    return from, to
  end

  --- What `name` with `op` gives, for the operators that cut or change a value.
  function changed(self, part: Syntax.Param, value: string): string
    local op = part.op
    local operand = part.arg or {}
    if op == "#" and part.arg == nil then return tostring(utf8.len(value) or #value) end
    if op == ":" then
      local size = utf8.len(value)
      local from, to = self:range(operand, size or #value)
      if to <= from then return "" end
      if size == nil then return value:sub(from + 1, to) end
      return value:sub(utf8.offset(value, from + 1) or 1, (utf8.offset(value, to + 1) or (#value + 1)) - 1)
    end
    local glob = self:pattern(operand)
    if op == "/" or op == "//" then
      if glob == "" then return value end
      local anchor = glob:match("^[#%%]")
      local source = Pattern.of_glob(if anchor ~= nil then glob:sub(2) else glob end)
      if anchor == "#" then
        source = "^(?:" .. source .. ")"
      elseif anchor == "%" then
        source = "(?:" .. source .. ")\\z"
      end
      local found = Regex.compile(source, "s")
      if found == nil then return value end
      local with = self:text(part.with or {})
      local out, _ = found:replace(value, (with:gsub("%$", "$$$$")), if op == "/" then 1 else nil end)
      return out
    end
    local least = #op == 1
    local source = if op:sub(1, 1) == "#" then "^(?:" .. Pattern.of_glob(glob, least) .. ")"
      else "^(" .. (if least then ".*" else ".*?" end) .. ")(?:" .. Pattern.of_glob(glob) .. ")\\z" end
    local pattern = Regex.compile(source, "s")
    local found = if pattern ~= nil then pattern:find(value) else nil end
    if found == nil then return value end
    if op:sub(1, 1) == "#" then return value:sub(found.stop + 1) end
    return found:group(1) or value
  end

  function add_param(self, part: Syntax.Param, into: Fields)
    local name, op, quoted = part.name, part.op, part.quoted
    local value = self:parameter(name)
    local many = name == "@" or name == "*"
    local bare = op:gsub("^:", "")
    if op ~= ":" and (bare == "-" or bare == "=" or bare == "?" or bare == "+") then
      -- In quotes, an expansion that gives nothing is an empty word. Only `"${@+w}"` with no parameters gives no word.
      if quoted and not (name == "@" and bare == "+" and value == nil) then into:add("", true) end
      local there = value ~= nil and not (op:sub(1, 1) == ":" and value == "")
      if bare == "+" then
        if there then self:walk(part.arg or {}, into, not quoted) end
        return
      end
      if not there then
        if bare == "-" then
          self:walk(part.arg or {}, into, not quoted)
          return
        end
        local text = self:text(part.arg or {})
        if bare == "?" then
          Flow.leave(2, name .. ": " .. (if text == "" then "is not set" else text end))
        end
        if name:find("^[%a_]") == nil then Flow.leave(2, "$" .. name .. " cannot be assigned") end
        self:set(name, text)
        value = text
      end
    elseif value == nil and self.options["u"] == true and not many then
      Flow.leave(2, name .. ": is not set")
    end
    if op == "#" and part.arg == nil then
      into:add(if many then tostring(#self.args) else self:changed(part, value or "") end, quoted)
      return
    end
    local plain = op == "" or bare == "-" or bare == "=" or bare == "?"
    local args = self.args
    if many and op == ":" then
      -- `${@:2}` takes the words from the second, and `${@:0}` the shell's name before them.
      local from, to = self:range(part.arg or {}, #args + 1)
      local some: mut {string} = {}
      for i = from, to - 1 do
        local one = if i == 0 then self.name else args[i] end
        if one ~= nil then some[#some + 1] = one end
      end
      args = some
      value = table.concat(some, self:separators():sub(1, 1))
      plain = true
    end
    if many and (into.split or name == "@") and (name == "@" or not quoted) then
      -- Each parameter is a word of its own.
      for i, one in ipairs(args) do
        if i > 1 then
          if into.split then into:cut() else into:add(" ", true) end
        end
        local text = if plain then one else self:changed(part, one) end
        if quoted then into:add(text, true) else into:spread(text, self:separators()) end
      end
      return
    end
    local text = value or ""
    if not plain then text = self:changed(part, text) end
    if quoted then into:add(text, true) else into:spread(text, self:separators()) end
  end

  function separators(self): string
    return self:get("IFS") or " \t\n"
  end

  --- The directory that a `~` or `~user` at the start of `text` names, and what follows it, or nil. `last` says that the
  --- word ends with `text`.
  function home(self, text: string, last: boolean): {dir: string, rest: string}?
    local name = text:match("^~([%w_.-]*)")
    if name == nil then return nil end
    local rest = text:sub(#name + 2)
    if (rest == "" and not last) or (rest ~= "" and rest:sub(1, 1) ~= "/") then return nil end
    local dir = self:get("HOME")
    if name ~= "" then
      local user, _ = Proc.user(name)
      dir = if user ~= nil then user.home else nil end
    end
    return if dir ~= nil then { dir = dir, rest = rest } else nil end
  end

  --- `word` as the value of a variable: not cut, and with a `~` also after each `:`.
  function value(self, word: Syntax.Word): string
    local out: mut {string} = {}
    for i, part in ipairs(word) do
      if part.kind == "text" and not part.quoted and part.text:find("~", 1, true) ~= nil then
        local pieces = String.split(part.text, ":")
        for j, piece in ipairs(pieces) do
          if j > 1 then out[#out + 1] = ":" end
          local home = if i == 1 or j > 1 then self:home(piece, j < #pieces or i == #word) else nil end
          out[#out + 1] = if home ~= nil then home.dir .. home.rest else piece end
        end
      else
        local text = self:text({ { kind = "text", text = "", quoted = true }, part })
        out[#out + 1] = text
      end
    end
    return table.concat(out)
  end

  --- Adds `word`, expanded, to `into`. Where `cut` is true, its own text is cut into words too.
  function walk(self, word: Syntax.Word, into: Fields, cut?: boolean)
    for i, part in ipairs(word) do
      if part.kind == "text" then
        local text = part.text
        if i == 1 and not part.quoted then
          local home = self:home(text, #word == 1)
          if home ~= nil then
            into:add(home.dir, true)
            text = home.rest
          end
        end
        if cut == true and not part.quoted then
          into:spread(text, self:separators())
        else
          into:add(text, part.quoted)
        end
      elseif part.kind == "param" then
        self:add_param(part, into)
      elseif part.kind == "capture" then
        local text = self:capture(part.body)
        if part.quoted then into:add(text, true) else into:spread(text, self:separators()) end
      else
        local text = tostring(self:sum(self:text(part.body)))
        if part.quoted then into:add(text, true) else into:spread(text, self:separators()) end
      end
    end
  end

  --- `word` as one text, which is not cut into words and names no files.
  function text(self, word: Syntax.Word): string
    local into: Fields = { done = {}, now = nil, split = false }
    self:walk(word, into)
    local now = into.now
    return if now ~= nil then table.concat(now.text) else "" end
  end

  --- `word` as a pattern, in which what was quoted stands for itself.
  function pattern(self, word: Syntax.Word): string
    local into: Fields = { done = {}, now = nil, split = false }
    self:walk(word, into)
    return escaped(into.now, Pattern.literal)
  end

  --- `word` as a regular expression, in which what was quoted stands for itself.
  function expression(self, word: Syntax.Word): string
    local into: Fields = { done = {}, now = nil, split = false }
    self:walk(word, into)
    return escaped(into.now, function(text: string): string
      return (text:gsub("[%^%$%.%[%]%*%+%?%(%)%{%}%|\\]", "\\%0"))
    end)
  end

  --- The words that `words` give: expanded, cut, and with the files that patterns name. Where they are a command that
  --- declares variables, its `name=value` are assignments.
  function words(self, words: {Syntax.Word}): mut {string}
    local out: mut {string} = {}
    for i, word in ipairs(words) do
      local first = word[1]
      if i > 1 and DECLARES[out[1] or ""] == true and first ~= nil and first.kind == "text" and not first.quoted then
        local name, rest = first.text:match("^([%a_][%w_]*=)(.*)$")
        if name ~= nil and rest ~= nil then
          local value: mut {Syntax.Part} = { { kind = "text", text = rest, quoted = false } }
          for j, part in ipairs(word) do
            if j > 1 then value[#value + 1] = part end
          end
          local text = self:value(value)
          out[#out + 1] = name .. text
          continue
        end
      end
      local into: Fields = { done = {}, now = nil, split = true }
      self:walk(word, into)
      into:cut()
      for _, field in ipairs(into.done) do
        local text = table.concat(field.text)
        local found: {string} = {}
        if field.wild and self.options["f"] ~= true then
          local glob = escaped(field, Pattern.literal)
          -- A `[` that no `]` closes is only itself, as in `[ -f x ]`.
          if glob:find("[*?]") ~= nil or glob:find("%[.+%]") ~= nil then
            found = self:files(glob)
          end
        end
        if #found == 0 then out[#out + 1] = text end
        for _, name in ipairs(found) do
          out[#out + 1] = name
        end
      end
    end
    return out
  end

  function is_directory(self, path: string): boolean
    local at, _ = Fs.stat(self:place(path))
    return at ~= nil and at.kind == "dir"
  end

  --- The files that the pattern `glob` names, in order.
  function files(self, glob: string): {string}
    local found: mut {string} = { if glob:sub(1, 1) == "/" then "/" else "" end }
    local steps: mut {string} = {}
    for step in glob:gmatch("[^/]+") do
      steps[#steps + 1] = step
    end
    for i = 1, #steps do
      local step = Array.at(steps, i)
      local last = i == #steps
      local next_found: mut {string} = {}
      local wild = step:find("[*?%[]") ~= nil
      for _, before in ipairs(found) do
        local names: {string}
        if wild then
          -- With no slash at its end, files that a program serves are listed at the first question.
          local bare = before:match("^(.+)/$") or before
          local listed, _ = Fs.list(self:place(if bare == "" then "." else bare end))
          names = listed or {}
        else
          names = { (step:gsub("\\(.)", "%1")) }
        end
        for _, name in ipairs(names) do
          if not wild or ((name:sub(1, 1) ~= "." or step:sub(1, 1) == "." or step:sub(1, 2) == "\\.") and Pattern.matches(step, name)) then
            local path = before .. name
            if not last then
              -- A list of what is no directory is empty, so a look before it says no more. A plain name is not listed.
              local listed_next = Array.at(steps, i + 1):find("[*?%[]") ~= nil
              if not wild or listed_next or self:is_directory(path) then
                next_found[#next_found + 1] = path .. "/"
              end
            elseif wild or Fs.lstat(self:place(path)) ~= nil then
              next_found[#next_found + 1] = path
            end
          end
        end
      end
      found = next_found
      Flow.breathe()
    end
    if glob:sub(-1) == "/" then
      local dirs: mut {string} = {}
      for _, path in ipairs(found) do
        if self:is_directory(path) then dirs[#dirs + 1] = path .. "/" end
      end
      return dirs
    end
    return found
  end

  --- The absolute path of `name`, which starts from the shell's directory if it is relative.
  function whole(self, name: string): string
    if name:sub(1, 1) == "/" then return name end
    -- Files that a program serves are asked for with one question where the path has no `.` in it.
    local rest = name:match("^%./+([^/].*)$")
    if rest ~= nil then return self:whole(rest) end
    return (if self.cwd == "/" then "" else self.cwd end) .. "/" .. name
  end

  --- The path that a system call takes for `name`, as [`Environment.place`] has it.
  function place(self, name: string): string
    return Environment.place(self, self:whole(name))
  end

  function set_variable(self, name: string, value: string): (true) | (nil, string, integer)
    if name:find("^[%a_][%w_]*$") == nil then
      return nil, "`" .. name .. "` cannot be the name of a variable", 0
    end
    if value:find("\0", 1, true) ~= nil then
      return nil, "a variable cannot hold a zero byte", 0
    end
    local held = self.vars[name]
    if held ~= nil and held.fixed then return nil, name .. ": is read only", 0 end
    self:export(name, value)
    return true
  end

  function drop_variable(self, name: string): (true) | (nil, string, integer)
    local held = self.vars[name]
    if held ~= nil and held.fixed then return nil, "is read only", sys.EACCES end
    self.vars[name] = nil
    return true
  end

  --- A shell with a copy of this one's state, whose changes are its own, and `streams` in place of its descriptors.
  function fork(self, streams: {integer: Flow.Open}, tasks?: mut {Poll.Task}, own?: boolean): Shell
    if own == true then self.session.shells = self.session.shells + 1 end
    local vars: mut {string: Variable} = {}
    for name, held in pairs(self.vars) do
      vars[name] = { value = held.value, exported = held.exported, fixed = held.fixed }
    end
    local functions: mut {string: Syntax.Node} = {}
    for name, body in pairs(self.functions) do
      functions[name] = body
    end
    local aliases: mut {string: string} = {}
    for name, body in pairs(self.aliases) do
      aliases[name] = body
    end
    local options: mut {string: boolean} = {}
    for name, on in pairs(self.options) do
      options[name] = on
    end
    local fds: mut {integer: Flow.Open} = {}
    for fd, open in pairs(self.fds) do
      if streams[fd] == nil then fds[fd] = open:hold() end
    end
    for fd, open in pairs(streams) do
      fds[fd] = open
    end
    -- What a shell ignores its parts ignore too; no other `trap` is theirs.
    local traps: mut {string: string} = {}
    for name, action in pairs(self.traps) do
      if action == "" then traps[name] = "" end
    end
    local limits: mut {string: sys.Limits} = {}
    for letter, one in pairs(self.limits) do
      limits[letter] = one
    end
    return {
      session = self.session, builtins = if own == true then self.commands else self.builtins end, commands = self.commands, applet = self.applet, vars = vars, functions = functions, aliases = aliases,
      options = options, args = self.args, name = self.name, cwd = self.cwd, names = self.names, beginning = false, status = self.status, fds = fds, traps = traps,
      tasks = tasks or self.tasks, leaving = nil, levels = 0, loops = 0, calls = self.calls, tested = self.tested, captured = nil,
      line = self.line, letter = self.letter, interactive = false, locals = nil,
      pid = if own == true then Jobs.shells + self.session.shells else self.pid end, parent = if own == true then self.pid else self.parent end,
      mask = self.mask, limits = limits, origin = if own == true then nil else self.origin or self end, killed = nil, closing = self.closing, apart = own ~= true and self.apart, caught = {}, main = false, last = false, beside_terminal = self.beside_terminal or tasks ~= nil,
    }
  end

  --- Sets the process's `umask` to this shell's, before it makes a file or starts a program.
  function ready(self)
    if self.session.mask == self.mask then return end
    local _ = sys.umask(self.mask)
    self.session.mask = self.mask
  end

  --- Runs `body` as the whole of this shell's life: then its `trap ... EXIT`, and it lets go of its descriptors.
  function finish(self, body: function(): integer): integer
    local status = self:guarded(function(): integer
      local got = body()
      if #self.caught > 0 then self:trapped() end
      return got
    end)
    local last = self.traps["EXIT"]
    if last ~= nil then
      self.traps["EXIT"] = nil
      self.status = status
      self.closing = true
      local after = self:guarded(function(): integer
        self:source(last)
        return status
      end)
      status = after
    end
    self:guarded(function(): integer
      for _, fd in ipairs({ 1, 2 }) do
        local open = self.fds[fd]
        if open ~= nil and open.output ~= nil then open.output:flush() end
      end
      return 0
    end)
    local errors = self.fds[2]
    for fd, open in pairs(self.fds) do
      if fd ~= 2 then
        open:drop()
        -- With nowhere to say it, saying it ends no more than itself.
        local told = self:guarded(function(): integer
          return if self:keeps(open) then 0 else 1 end
        end)
        if status == 0 then status = told end
      end
    end
    if errors ~= nil then
      if errors.output ~= nil then
        self:guarded(function(): integer
          errors.output:flush()
          return 0
        end)
      end
      errors:drop()
      if errors.lost ~= nil and status == 0 then status = 1 end
    end
    self.fds = {}
    Environment.close(self)
    return status
  end

  --- What `body` returns, or the status with which it was ended, having said why.
  function guarded(self, body: function(): integer): integer
    local status = 0
    local ok, trouble = pcall(function() status = body() end)
    if ok then return status end
    local quit = Flow.quit_of(trouble)
    if quit ~= nil then
      local why = quit.why
      if why ~= nil then
        local _, _ = pcall(function() self:say(why) end)
      end
      return quit.status
    end
    error(trouble, 0)
  end

  --- Reads and runs `text`. The shell ends with it where `last` is true.
  function source(self, text: string, last?: boolean): integer
    local lines = Syntax.lines(text, self.aliases)
    local status = 0
    while self.leaving == nil do
      local read = lines()
      if read.why ~= nil then Flow.leave(2, "syntax: " .. read.why) end
      if read.list == nil then break end
      -- `set -n` reads and runs nothing.
      if self.options["n"] ~= true or self.interactive then
        self.last = last == true and read.last
        status = self:run(read.list)
      end
    end
    return status
  end

  --- Runs a node, and keeps its status.
  function run(self, node: Syntax.Node): integer
    Flow.breathe()
    local status = self:step(node)
    self.status = status
    if #self.caught > 0 then self:trapped() end
    if self.closing then return status end
    local killed = (self.origin or self).killed
    if killed ~= nil and not self.apart then Flow.leave(killed) end
    if self.session.ended then Flow.leave(130) end
    return status
  end

  --- Runs the `trap` of each signal that came.
  function trapped(self)
    local status = self.status
    while true do
      local name = table.remove(self.caught, 1)
      if name == nil then break end
      local action = self.traps[name]
      if action ~= nil then self:source(action) end
    end
    self.status = status
  end

  --- Runs a node whose failure is a test.
  function test(self, node: Syntax.Node): integer
    self.tested = self.tested + 1
    local status = self:run(node)
    self.tested = self.tested - 1
    return status
  end

  --- Ends the shell after a failure, where `set -e` says so.
  function checked(self, status: integer): integer
    if status ~= 0 and self.options["e"] == true and self.tested == 0 and self.leaving == nil then
      Flow.leave(status)
    end
    return status
  end

  function step(self, node: Syntax.Node): integer
    -- A `trap` runs after the last command.
    local ends = self.last and next(self.traps) == nil
    self.last = false
    if node.kind == "simple" then
      return self:checked(self:simple(node, ends))
    elseif node.kind == "list" then
      local status = 0
      for i, part in ipairs(node.parts) do
        if node.apart[i] == true then
          self:beside(shown(part), function(inner: Shell): integer return inner:run(part) end)
          status = 0
        else
          self.last = ends and i == #node.parts
          status = self:run(part)
        end
        if self.leaving ~= nil then break end
      end
      return status
    elseif node.kind == "chain" then
      local last = #node.parts
      local first = Array.at(node.parts, 1)
      local status = self:test(first)
      for i = 2, last do
        if self.leaving ~= nil then break end
        local op = node.ops[i - 1]
        if (op == "&&") == (status == 0) then
          local part = Array.at(node.parts, i)
          self.last = ends and i == last
          status = if i == last then self:run(part) else self:test(part) end
        end
      end
      return status
    elseif node.kind == "pipeline" then
      local status: integer
      if node.negated then
        self.tested = self.tested + 1
        status = self:pipeline(node.stages)
        self.tested = self.tested - 1
        return if status == 0 then 1 else 0 end
      end
      self.last = ends and #node.stages == 1
      return self:checked(self:pipeline(node.stages))
    elseif node.kind == "if" then
      for i, test in ipairs(node.tests) do
        local status = self:test(test)
        if self.leaving ~= nil then return status end
        if status == 0 then
          self.last = ends
          return self:run(Array.at(node.bodies, i))
        end
      end
      if node.otherwise ~= nil then
        self.last = ends
        return self:run(node.otherwise)
      end
      return 0
    elseif node.kind == "loop" then
      return self:looped(function(): boolean
        local status = self:test(node.test)
        return self.leaving == nil and (status == 0) ~= node.until_it
      end, node.body)
    elseif node.kind == "for" then
      local words = if node.words == nil then self.args else self:words(node.words) end
      local i = 0
      return self:looped(function(): boolean
        i = i + 1
        local word = words[i]
        if word == nil then return false end
        self:set(node.name, word)
        return true
      end, node.body)
    elseif node.kind == "case" then
      local subject = self:text(node.subject)
      local status = 0
      local on = false
      for _, arm in ipairs(node.arms) do
        for _, pattern in ipairs(arm.patterns) do
          if on then break end
          on = Pattern.matches(self:pattern(pattern), subject)
        end
        if on then
          self.last = ends and arm.ending ~= ";&"
          status = self:run(arm.body)
          if arm.ending ~= ";&" or self.leaving ~= nil then break end
        end
      end
      return status
    elseif node.kind == "group" then
      if not node.apart then
        self.last = ends
        return self:run(node.body)
      end
      local inner = self:fork({})
      local status = 0
      self:deeper(function()
        status = inner:finish(function(): integer
          inner.last = ends
          return inner:run(node.body)
        end)
      end)
      return self:checked(status)
    elseif node.kind == "function" then
      self.functions[node.name] = node.body
      return 0
    end
    return self:redirected(node.redirects, function(): integer return self:run(node.body) end)
  end

  function looped(self, more: function(): boolean, body: Syntax.List): integer
    local status = 0
    self.loops = self.loops + 1
    while true do
      local on = more()
      if on then status = self:run(body) end
      if self.leaving == "break" or self.leaving == "continue" then
        self.levels = self.levels - 1
        if self.levels > 0 and self.loops > 1 then break end
        local how = self.leaving
        self.leaving = nil
        if how == "break" then break end
      elseif self.leaving ~= nil or not on then
        break
      end
    end
    self.loops = self.loops - 1
    return status
  end

  --- Runs each stage in a shell of its own, joined by pipes: the status of the last.
  function pipeline(self, stages: {Syntax.Node}): integer
    if #stages == 1 then return self:run(Array.at(stages, 1)) end
    local statuses = self:joined(#stages, function(inner: Shell, i: integer): integer
      return inner:run(Array.at(stages, i))
    end)
    local status = statuses[#stages] or 1
    if self.options["pipefail"] == true then
      for i = #stages, 1, -1 do
        if status == 0 then status = statuses[i] or 1 end
      end
    end
    return status
  end

  --- Runs `run` once for each of `count` stages, in a shell of its own each, joined by pipes: the status of each. The pipe
  --- after a stage goes from its descriptor 1 to 0 of the next, or between those that `between` has for it.
  function joined(self, count: integer, run: function(Shell, integer): integer, between?: {integer: Ends}): {integer: integer}
    self:writes(1):flush()
    local statuses: mut {integer: integer} = {}
    local tasks: mut {Poll.Task} = {}
    local from: Flow.Open? = nil
    for i = 1, count do
      local streams: mut {integer: Flow.Open} = {}
      local before, after = if between ~= nil then between[i - 1] else nil end, if between ~= nil then between[i] else nil end
      if from ~= nil then streams[if before ~= nil then before.reads else 0 end] = from end
      if i < count then
        local pipe = Flow.pipe()
        streams[if after ~= nil then after.writes else 1 end] = pipe.to
        from = pipe.from
      end
      local inner = self:fork(streams)
      local task = Poll.spawn(function()
        statuses[i] = inner:finish(function(): integer return run(inner, i) end)
      end)
      tasks[i] = task
      self.tasks[#self.tasks + 1] = task
    end
    local why: Failure? = nil
    for _, task in ipairs(tasks) do
      local ok, trouble = task:join()
      if ok == nil and why == nil then
        why = trouble
        for _, other in ipairs(tasks) do
          other:cancel()
        end
      end
    end
    for _ = 1, #tasks do
      self.tasks[#self.tasks] = nil
    end
    if why ~= nil then Flow.give_up(why) end
    return statuses
  end

  --- Has a copy of this shell run `run` beside it, as a job, which `jobs` shows as `text`.
  function beside(self, text: string, run: function(Shell): integer)
    self:writes(1):flush()
    local session = self.session
    local tasks: mut {Poll.Task} = {}
    -- A job has no input of the shell's.
    local inner = self:fork({ [0] = Flow.reader(Flow.text("")) }, tasks)
    inner.apart = true
    session.made = session.made + 1
    local id = session.made
    local done: mut {integer} = {}
    local task = Poll.spawn(function()
      local status = inner:finish(function(): integer return run(inner) end)
      done[1] = status
      local job = session.jobs[id]
      if job ~= nil then
        job.status = if job.signal ~= nil then 128 + job.signal! else status end
        if job.signal == nil and session.changed ~= nil then session.changed!() end
      end
      -- What waits for a job asks soon: a script that starts them for ever keeps the last.
      session.over = session.over + 1
      session.ends[session.over] = id
      local old = session.ends[session.over - 1000]
      if old ~= nil and not self.interactive then session.jobs[old] = nil end
      session.ends[session.over - 1000] = nil
    end)
    session.jobs[id] = { id = id, text = text, task = task, tasks = tasks, status = done[1] }
    session.last_job = id
    if session.changed ~= nil then session.changed!() end
    if self.interactive then
      self:writes(2):write("[" .. tostring(id) .. "] " .. tostring(Jobs.above + id) .. "\n")
      self:writes(2):flush()
    end
  end

  --- Ends `job` as `signal` would.
  function end_job(self, job: Job, signal: integer)
    job.signal = signal
    for _, task in ipairs(job.tasks) do
      task:cancel()
    end
    job.task:cancel()
    if self.session.changed ~= nil then self.session.changed!() end
  end

  --- Runs `body` with descriptors changed as `redirects` say.
  function redirected(self, redirects: {Syntax.Redirect}, body: function(): integer): integer
    if #redirects == 0 then return body() end
    local was: mut {integer: Flow.Open | false} = {}
    local status = 1
    local able = false
    local ok, trouble = pcall(function()
      able = self:redirect(redirects, was)
      if not able then return end
      status = body()
      for fd in pairs(was) do
        local open = self.fds[fd]
        if open ~= nil and open.output ~= nil then open.output:flush() end
      end
    end)
    local kept = true
    for fd, before in pairs(was) do
      local open = self.fds[fd]
      self:put(fd, if before == false then nil else before end)
      if open ~= nil and not self:keeps(open) then kept = false end
    end
    if not ok then error(trouble, 0) end
    if able and not kept and status == 0 then return self:checked(1) end
    return if able then status else self:checked(1) end
  end

  --- Whether all that was written to `open`, which was let go of, is kept; it says why not.
  function keeps(self, open: Flow.Open): boolean
    local lost = open.lost
    if lost == nil then return true end
    open.lost = nil
    if lost.errno ~= sys.EINTR then self:say(lost.message) end
    return false
  end

  --- Has the descriptor `fd` stand for `open`, and lets go of what it stood for.
  function put(self, fd: integer, open?: Flow.Open)
    local before = self.fds[fd]
    if open == nil then self.fds[fd] = nil else self.fds[fd] = open end
    if before ~= nil then before:drop() end
  end

  --- Changes the descriptors as `redirects` say, and keeps what each stood for in `was`, false for nothing. It says why it
  --- cannot.
  function redirect(self, redirects: {Syntax.Redirect}, was: mut {integer: Flow.Open | false}): boolean
    local fds = self.fds
    local function change(fd: integer, open?: Flow.Open)
      if was[fd] == nil then
        local before = fds[fd]
        if before == nil then was[fd] = false else was[fd] = before end
        -- What `was` holds now is let go of there.
        fds[fd] = nil
      end
      self:put(fd, open)
    end
    for _, one in ipairs(redirects) do
      local op = one.op
      local fd = one.fd or (if op:sub(1, 1) == "<" then 0 else 1 end)
      if op == "<<" or op == "<<-" then
        change(fd, Flow.reader(Flow.text(self:text(one.target))))
      elseif op == "<<<" then
        change(fd, Flow.reader(Flow.text(self:text(one.target) .. "\n")))
      else
        local names = self:words({ one.target })
        local name = names[1]
        if name == nil or #names > 1 then
          self:say("a redirection must name one file")
          return false
        end
        local both = op == "&>" or op == "&>>" or (op == ">&" and name:find("^[%d-]+$") == nil)
        if (op == ">&" or op == "<&") and not both then
          if name == "-" then
            change(fd)
          else
            local from = fds[math.tointeger(tonumber(name)) or -1]
            if from == nil then
              self:say(name .. ": Bad file descriptor")
              return false
            end
            change(fd, from:hold())
          end
        else
          local how = if op == "&>" or op == ">&" or op == ">|" then ">" elseif op == "&>>" then ">>" else op end
          if how == ">" and self.options["C"] == true and op ~= ">|" then
            -- `set -C` makes a new file, or writes to what is no file, as /dev/null.
            local there, _ = Fs.stat(self:place(name))
            if there == nil or there.kind == "file" then how = ">!" end
          end
          self:writes(1):flush()
          local open, why = Commands.open_file(self, name, if name == "" then "" else self:place(name) end, how)
          if open == nil then
            self:say(name .. ": " .. why.message)
            return false
          end
          change(fd, open)
          if both then change(2, open:hold()) end
        end
      end
    end
    return true
  end

  function assign(self, one: Syntax.Assign)
    local value = self:value(one.value)
    if one.more then value = (self:get(one.name) or "") .. value end
    self:set(one.name, value)
  end

  --- Runs `[[`: each word is expanded where it is tested, and none is cut or names files.
  function double(self, node: Syntax.Simple): integer
    if self.options["x"] == true then self:trace(node, { shown(node) }) end
    return self:attempt("[[", nil, function(command: Commands.Command): integer
      return Test.double(command, node.words, self)
    end)
  end

  --- Runs one command, with which the shell ends where `ends` is true.
  function simple(self, node: Syntax.Simple, ends: boolean): integer
    self.line = node.line
    self.captured = nil
    if node.test then return self:double(node) end
    local argv = self:words(node.words)
    local name = argv[1]
    if self.options["x"] == true then self:trace(node, argv) end
    if name == nil then
      return self:redirected(node.redirects, function(): integer
        for _, one in ipairs(node.assigns) do
          self:assign(one)
        end
        return self.captured or 0
      end)
    end
    if name == "exec" then
      -- What it opens stays open.
      local was: mut {integer: Flow.Open | false} = {}
      self:writes(1):flush()
      if not self:redirect(node.redirects, was) then Flow.leave(1) end
      local kept = true
      for _, before in pairs(was) do
        if before ~= false then
          before:drop()
          if not self:keeps(before) then kept = false end
        end
      end
      for _, one in ipairs(node.assigns) do
        self:assign(one)
        self:export(one.name)
      end
      if #argv == 1 then return if kept then 0 else self:checked(1) end end
      local program = argv[2] or ""
      if self.builtins[program] == nil and self.applet(program) == nil and self.session.find(program, self:get("PATH") or "", self.cwd, self.names) == nil then
        local status = self:invoke(Commands.after(argv, 1), true)
        if self.interactive then return status end
        Flow.leave(status)
      end
      -- The program stands in the shell's place, and so no `trap` is left.
      self.traps["EXIT"] = nil
      -- The first shell ends here wherever its `exec` is; a part of it, as `( )` is, ends alone.
      Flow.leave(self:invoke(Commands.after(argv, 1), true, ends or self.main))
    end
    return self:redirected(node.redirects, function(): integer
      if #node.assigns == 0 then return self:invoke(argv, false, ends) end
      -- The variables before a command are the command's alone.
      local was: mut {string: Variable | false} = {}
      for _, one in ipairs(node.assigns) do
        local held = self.vars[one.name]
        if was[one.name] == nil then
          was[one.name] = if held ~= nil then { value = held.value, exported = held.exported, fixed = held.fixed } else false end
        end
        self:assign(one)
        self:export(one.name)
      end
      local status = 0
      local ok, trouble = pcall(function() status = self:invoke(argv, false, ends) end)
      self:restore(was)
      if not ok then error(trouble, 0) end
      return status
    end)
  end

  --- Puts back variables as they were; false for one that was not there.
  function restore(self, was: {string: Variable | false})
    for name, held in pairs(was) do
      if held == false then self.vars[name] = nil else self.vars[name] = held end
    end
  end

  function trace(self, node: Syntax.Simple, argv: {string})
    local words: mut {string} = {}
    for _, one in ipairs(node.assigns) do
      words[#words + 1] = one.name .. "=..."
    end
    for _, word in ipairs(argv) do
      words[#words + 1] = Syntax.quote(word)
    end
    self:writes(1):flush()
    self:writes(2):write((self:get("PS4") or "+ ") .. table.concat(words, " ") .. "\n")
    self:writes(2):flush()
  end

  --- Runs a command with the shell's streams: a function, one of the shell's own, or a program. `plain` leaves out the
  --- functions. The shell ends with the command where `ends` is true.
  function invoke(self, argv: {string}, plain?: boolean, ends?: boolean): integer
    local name = argv[1] or ""
    if plain ~= true then
      local body = self.functions[name]
      if body ~= nil then return self:call(body, argv, ends) end
    end
    local builtin = self.builtins[name]
    local applet = if builtin == nil and not (#argv == 1 and self.session.alone(name)) then self.applet(name) else nil end
    self:ready()
    return self:attempt(name, applet, function(command: Commands.Command): integer
      return if builtin ~= nil then builtin(self, command) elseif applet ~= nil then applet.run(command) else self:program(argv, ends) end
    end, Commands.after(argv, 1))
  end

  --- What `run` returns for the command `name`, or the status it was ended with, having said why.
  function attempt(self, name: string, applet: Commands.Applet?, run: function(Commands.Command): integer, args?: {string}): integer
    local command = Commands.new(name, args or {}, { input = self:reads(), out = self:writes(1), err = self:writes(2) },
      self, if applet ~= nil then applet.usage else self.session.usages[name] or "" end)
    local status = 0
    local ok, trouble = pcall(function()
      status = run(command)
      command.out:flush()
    end)
    local kept = command:close()
    if ok then return if kept or status ~= 0 then status else 1 end end
    local quit = Flow.quit_of(trouble)
    if quit ~= nil then
      if quit.whole then error(trouble, 0) end
      local why = quit.why
      if quit.status == 141 then
        -- Its reader has gone, so what it still holds goes nowhere.
        command.out.held = {}
        command.out.size = 0
        if self.traps["PIPE"] == "" then
          self:say(name .. ": write error: Broken pipe")
          return 1
        end
        -- The signal goes to what writes: the shell for its own `echo`, and for others a program of their own.
        if applet == nil then Flow.leave(141) end
      elseif why ~= nil then
        self:say(name .. ": " .. why)
      else
        command.out:flush()
      end
      return quit.status
    end
    -- A fault of one command is no end of the shell.
    self:say(name .. ": " .. tostring(trouble))
    return 1
  end

  function call(self, body: Syntax.Node, argv: {string}, ends?: boolean): integer
    local args, locals, loops, letter = self.args, self.locals, self.loops, self.letter
    self.args = Commands.after(argv, 1)
    local own: mut {string: Variable | false} = {}
    self.locals = own
    self.loops = 0
    local status = 0
    local ok, trouble = pcall(function()
      self:deeper(function()
        self.last = ends == true
        status = self:run(body)
      end)
    end)
    if self.leaving == "return" then
      self.leaving = nil
      status = self.levels
    end
    self:restore(own)
    -- With an `OPTIND` of its own it read options of its own.
    if own["OPTIND"] ~= nil then self.letter = letter end
    self.args, self.locals, self.loops = args, locals, loops
    if not ok then error(trouble, 0) end
    return status
  end

  --- Whether a job of the session still runs, in this process.
  function busy(self): boolean
    for _, job in pairs(self.session.jobs) do
      if not job.task:has_ended() then return true end
    end
    return false
  end

  --- Runs a program, or a file of commands. The program takes the shell's place where `ends` is true and it can.
  function program(self, argv: {string}, ends?: boolean): integer
    local name = argv[1] or ""
    if name == "" then
      self:say("empty command name")
      return 127
    end
    for _, fd in ipairs({ 1, 2 }) do
      self:writes(fd):flush()
    end
    local typed: mut {string} = Commands.after(argv, 0)
    -- The system has no `/env` that the path of a program could go through.
    if name:find("/", 1, true) ~= nil and self:whole(name):find("/env", 1, true) ~= nil then
      typed[1] = Environment.passed(self, self:whole(name))
    end
    local status = self.session.launch({ argv = typed, cwd = self.cwd, names = self.names, env = self:environment(), streams = self.fds, beside = self.beside_terminal, limits = self.limits,
      last = ends == true, yields = if ends == true and not self:busy() then self.session.yields else nil end })
    if status ~= nil then return status end
    if name:find("/", 1, true) ~= nil then
      local there, why = Fs.stat(self:place(name))
      if there == nil then
        self:say(name .. ": " .. why.message)
        return 127
      end
      if there.kind == "dir" then
        self:say(name .. ": Is a directory")
        return 126
      end
      -- A page keeps no marks of what may be run.
      if self.session.marked and (there.mode & 0x49) == 0 then
        self:say(name .. ": Permission denied; `sh " .. name .. "` runs a file of commands")
        return 126
      end
      if name:sub(-3) == ".tl" then
        local words: mut {string} = { "cosmic" }
        for _, word in ipairs(argv) do
          words[#words + 1] = word
        end
        return self:program(words, ends)
      end
      return self:script(name, Commands.after(argv, 1))
    end
    self:say(name .. ": command not found; run `help` to list commands")
    return 127
  end

  --- Runs the file `name` as a shell of its own.
  function script(self, name: string, args: {string}): integer
    local text, why = Fs.read(self:place(name))
    if text == nil then
      self:say(name .. ": " .. why.message)
      return 127
    end
    local inner = self:fork({}, nil, true)
    inner.args = args
    inner.name = name
    inner.functions = {}
    for var, held in pairs(inner.vars) do
      if not held.exported then inner.vars[var] = nil end
    end
    inner.vars["IFS"] = { value = " \t\n", exported = false, fixed = false }
    inner.options = {}
    inner.tested = 0
    local status = 0
    self:deeper(function()
      status = inner:finish(function(): integer return inner:source(text) end)
    end)
    return status
  end

  --- Runs a shell of its own as the line of `sh` says.
  function shell(self, args: {string}): integer
    local line, wrong = Line.read(args)
    if line == nil then Flow.quit(2, wrong) end
    local inner = self:fork({}, nil, true)
    inner.functions = {}
    for var, held in pairs(inner.vars) do
      if not held.exported then inner.vars[var] = nil end
    end
    inner.vars["IFS"] = { value = " \t\n", exported = false, fixed = false }
    inner.options = line.options
    inner.name = line.name
    inner.args = line.args
    inner.tested = 0
    local status = 0
    self:deeper(function()
      status = inner:finish(function(): integer
        local text, file = line.text, line.file
        if text ~= nil then return inner:source(text) end
        if file == nil then return inner:source(inner:reads():all()) end
        local read, why = Fs.read(inner:place(file))
        if read == nil then Flow.leave(127, why.message) end
        return inner:source(read)
      end)
    end)
    return status
  end

  --- Runs `argv` for a command such as `xargs`.
  function start(self, argv: {string}, streams: {integer: Flow.Open}, env?: {string: string}, directory?: string): integer
    local held: mut {integer: Flow.Open} = {}
    for fd, open in pairs(streams) do
      held[fd] = open:hold()
    end
    for _, fd in ipairs({ 1, 2 }) do
      self:writes(fd):flush()
    end
    local inner = self:fork(held)
    if directory ~= nil then inner.cwd = directory end
    if env ~= nil then
      for var, was in pairs(inner.vars) do
        if was.exported then inner.vars[var] = nil end
      end
      for var, value in pairs(env) do
        inner.vars[var] = { value = value, exported = true, fixed = false }
      end
    end
    return inner:finish(function(): integer return inner:invoke(argv) end)
  end
end

local record Shells
  type Shell = Shell
  type Session = Session
  type Variable = Variable
  type Job = Job
  type Launch = Launch
  type Ends = Ends
  type Builtin = function(Shell, Commands.Command): integer
  --- What a shell starts with.
  record Start
    builtins: {string: Builtin}
    commands: {string: Builtin}
    applet: function(string): Commands.Applet?
    vars: mut {string: Variable}
    options: mut {string: boolean}
    args: {string}
    name: string
    cwd: string
    fds: {integer: Flow.Open}
    interactive: boolean
    pid: integer
    parent: integer
    mask: integer
  end
end

--- The first shell of `session`.
function Shells.new(session: Shells.Session, start: Shells.Start): Shells.Shell
  local fds: mut {integer: Flow.Open} = {}
  for fd, open in pairs(start.fds) do
    fds[fd] = open
  end
  return {
    session = session, builtins = start.builtins, commands = start.commands, applet = start.applet, vars = start.vars, functions = {}, aliases = {},
    options = start.options, args = start.args, name = start.name, cwd = start.cwd, names = nil, beginning = false, status = 0, fds = fds, traps = {}, caught = {}, limits = {}, origin = nil, killed = nil, closing = false, apart = false, tasks = {},
    leaving = nil, levels = 0, loops = 0, calls = 0, tested = 0, captured = nil, line = 0, letter = 2, interactive = start.interactive,
    locals = nil, pid = start.pid, parent = start.parent, mask = start.mask, main = true, last = false, beside_terminal = false,
  }
end

return Shells
