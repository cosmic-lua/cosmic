--- Inferno's shell: its variables, which hold lists of words and blocks, and what each command of
--- [`internal.shell.inferno.syntax`] does. It follows Inferno's `appl/cmd/sh/sh.y`. The programs, the files, the pipes and
--- the jobs are those of a shell of [`internal.shell.shell`], which each process of this one has.

local Array = require("cosmic.array")
local Flow = require("internal.shell.flow")
local Pattern = require("internal.shell.pattern")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local Syntax = require("internal.shell.inferno.syntax")
local type Failure = require("cosmic.failure")
local type Shells = require("internal.shell.shell")
local type Plain = require("internal.shell.syntax")

--- One element of a list. While a word is made, it has the marks of [`Syntax.WILD`].
local type Value = string | Syntax.Block

local record Variable
  mut value: {Value}
  --- What the environment had, while nothing else was set.
  mut raw?: string
end

--- The variables of a block that runs. Those of the outermost are what programs get.
local record Scope
  vars: mut {string: Variable}
  parent?: Scope
  --- The options `e` and `x`, which a block may change for itself.
  options: mut {string: boolean}
end

--- An exception: `raise`, or a fault.
local class Raised
  name: string
  --- Whether a message said it already.
  told: boolean
end

--- What `exit` ends a process with.
local class Ended
  status: string
end

--- A redirection that is ready: to a file, to a descriptor, or to a pipe that is open.
local record Door
  op: string
  fd?: integer
  file?: string
  from?: integer
  open?: Flow.Open
end

--- Variables that no program gets.
local PRIVATE <const>: {string: boolean} = { ["0"] = true, ["*"] = true, status = true }

--- Variables whose value from outside is one word, whatever it has in it.
local WHOLE <const>: {string: boolean} = { PWD = true, OLDPWD = true, TMPDIR = true }

--- The names of these for programs, and here.
local OUTSIDE <const>: {string: string} = { path = "PATH", home = "HOME" }

local function text_of(value: Value): string
  return if value is string then value else Syntax.text(value) end
end

local function texts_of(values: {Value}): mut {string}
  local out: mut {string} = {}
  for i, value in ipairs(values) do
    out[i] = text_of(value)
  end
  return out
end

--- Whether `value` can run as a block.
local function is_block(value: Value): boolean
  return if value is string then value:sub(1, 1) == "{" else true end
end

--- `word`, whose marks say what is special in it, as a pattern of [`Pattern`].
local function glob_of(word: string): string
  local out: mut {string} = {}
  local at = 1
  local class = false
  while at <= #word do
    local ch = word:sub(at, at)
    if ch == Syntax.WILD then
      at = at + 1
      ch = word:sub(at, at)
      if class or (ch == "[" and not word:find("^[^/]+%]", at + 1)) then
        ch = Pattern.literal(ch)
      elseif ch == "[" then
        class = true
        local after = word:sub(at + 1, at + 1)
        if after == "~" then
          ch = "[^"
          at = at + 1
        elseif after == "!" or after == "^" then
          ch = "[\\" .. after
          at = at + 1
        end
      end
      out[#out + 1] = ch
    elseif class and (ch == "-" or ch == "]") then
      class = ch == "-"
      out[#out + 1] = ch
    else
      out[#out + 1] = Pattern.literal(ch)
    end
    at = at + 1
  end
  return table.concat(out)
end

--- Where the language is described, said after a line that is not of it.
local PAGE <const> = "`cosmic sh --inferno --help` describes the language"

--- What to write for a command that other shells have and this one does not.
local INSTEAD <const>: {string: string} = {
  ["else"] = "write the last block with no word before it: if {condition} {commands} {others}",
  ["elif"] = "write more pairs of blocks: if {condition} {commands} {condition} {commands} {others}",
  ["then"] = "write if {condition} {commands} {others}",
  ["do"] = "write for x in a b {commands}, or while {condition} {commands}",
  ["switch"] = "write if {~ $x a b} {commands} {~ $x c} {commands} {others}",
  ["case"] = "write if {~ $x a b} {commands} {~ $x c} {commands} {others}",
  ["break"] = "write raise break",
  ["continue"] = "write raise continue",
  ["return"] = "a function ends with its last command; `status NAME` gives it a status, and `raise NAME` ends it early",
  ["function"] = "write fn name {commands}",
  export = "every program gets the variables: write name=value",
  ["local"] = "write name:=value",
  set = "write name=value; `flag e +` ends the script at the first command that fails",
  unset = "write name=()",
  shift = "write *=${tl $*}",
  eval = "a block is a value: x={commands}, and then $x runs it",
  source = "write run FILE",
  ["."] = "write run FILE",
  trap = "write rescue '*' {what to do after a fault} {commands}",
  let = "write n=${expr $n 1 +}",
  ["[["] = "write ~ $x pattern, or ftest -f FILE",
  alias = "write fn name {command $*}",
  type = "write whatis NAME",
  which = "write whatis NAME",
  command = "write builtin NAME",
}

--- Raises the exception `name`; `told` where a message said it.
local function raise(name: string, told?: boolean): never
  local one: Raised = { name = name, told = told == true }
  error(one, 0)
end

--- `text` cut at each character of `marks`, without empty words.
local function cut(text: string, marks: string): {string}
  local out: mut {string} = {}
  local at = 1
  for i = 1, #text + 1 do
    if i > #text or String.contains(marks, text:sub(i, i)) then
      if i > at then out[#out + 1] = text:sub(at, i - 1) end
      at = i + 1
    end
  end
  return out
end

--- The command `words`, with `first` in place of its name.
local function in_place(first: Value?, words: {Value}): {Value}
  local out: mut {Value} = { first or "" }
  for i, word in ipairs(words) do
    if i > 1 then out[#out + 1] = word end
  end
  return out
end

--- What `body` returns, or what `exit` in it says.
local function contained(body: function(): string): string
  local status = ""
  local ok, trouble = pcall(function() status = body() end)
  if ok then return status end
  if trouble is Ended then return trouble.status end
  error(trouble, 0)
end

--- `status` as a program's: 0 where it is empty, the number that it is, or 1.
local function code_of(status: string): integer
  if status == "" then return 0 end
  local number = math.tointeger(tonumber(status:match("^%d+$") or ""))
  return if number ~= nil and number > 0 and number < 256 then number else 1 end
end

local class Inferno
  base: Shells.Shell
  commands: {string: Command}
  givers: {string: Giver}
  mut scope: Scope
  --- The status of the last command: "" where it did what it should.
  mut status: string
  --- The variables that `base` was last given for its programs.
  mut given: {string: string}
  --- Whether the variables changed since.
  mut stale: boolean
  --- Whether `pctl forkns` ran in the innermost `@`.
  mut forked: boolean

  type Command = function(Inferno, {Value}): string
  type Giver = function(Inferno, {Value}): {Value}

  --- Raises the exception `name`, having said `why`.
  function fail(self, name: string, why: string): never
    self.base:say(why)
    raise(name, true)
  end

  function usage(self, text: string): never
    self.base:say("usage: " .. text)
    self:fail("usage", PAGE)
  end

  --- The variable `name` of the innermost block that has it, and whether it is one that programs get.
  function find(self, name: string): Variable?, boolean
    local scope: Scope? = self.scope
    while scope ~= nil do
      local held = scope.vars[name]
      if held ~= nil then return held, scope.parent == nil end
      scope = scope.parent
    end
    return nil, true
  end

  function get(self, name: string): {Value}
    if name == "status" then return { self.status } end
    if name == "PATH" then
      local dirs = self:get("path")
      return if #dirs == 0 then {} else { table.concat(texts_of(dirs), ":") } end
    end
    if name == "HOME" then return self:get("home") end
    if name:find("^[1-9]%d*$") ~= nil then
      local one = self:get("*")[math.tointeger(tonumber(name)) or 0]
      return if one ~= nil then { one } else {} end
    end
    local held = self:find(name)
    return if held ~= nil then held.value else {} end
  end

  --- Sets a variable, in the innermost block that has it.
  function set(self, name: string, value: {Value})
    if name == "PATH" then
      name = "path"
      value = String.split(table.concat(texts_of(value), ":"), ":")
    elseif name == "HOME" then
      name = "home"
    end
    local held, shared = self:find(name)
    if held ~= nil then
      held.value, held.raw = value, nil
    else
      local scope = self.scope
      while scope.parent ~= nil do scope = scope.parent! end
      scope.vars[name] = { value = value, raw = nil }
    end
    if shared then self.stale = true end
  end

  --- Sets a variable of the block that runs, which no program gets.
  function own(self, name: string, value: {Value})
    local scope = self.scope
    scope.vars[name] = { value = value, raw = nil }
    if scope.parent == nil then self.stale = true end
  end

  function push(self)
    local options: mut {string: boolean} = {}
    for letter, on in pairs(self.scope.options) do
      options[letter] = on
    end
    self.scope = { vars = {}, parent = self.scope, options = options }
  end

  --- Runs `body` with variables of its own.
  function apart<T>(self, body: function(): T): T
    local before = self.scope
    self:push()
    local out: mut {T} = {}
    local ok, trouble = pcall(function() out[1] = body() end)
    self.scope = before
    if not ok then error(trouble, 0) end
    return Array.at(out, 1)
  end

  --- Takes a variable that programs have, as the text `raw`.
  function import(self, name: string, raw: string)
    local scope = self.scope
    while scope.parent ~= nil do scope = scope.parent! end
    local value: {Value}
    if name == "PATH" then
      name, value = "path", String.split(raw, ":")
    elseif name == "HOME" then
      name, value = "home", { raw }
    elseif WHOLE[name] == true then
      value = { raw }
    else
      value = Syntax.unquoted(raw)
    end
    scope.vars[name] = { value = value, raw = raw }
    self.stale = true
  end

  --- The variables that a program gets: a list as [`Syntax.quoted`] gives it.
  function environment(self): {string: string}
    local scope = self.scope
    while scope.parent ~= nil do scope = scope.parent! end
    local out: mut {string: string} = {}
    for name, held in pairs(scope.vars) do
      if PRIVATE[name] == true or #held.value == 0 or name:find("=", 1, true) ~= nil then
        continue
      end
      local words = texts_of(held.value)
      if name == "path" then
        out["PATH"] = table.concat(words, ":")
      elseif held.raw ~= nil then
        out[OUTSIDE[name] or name] = held.raw!
      elseif name == "home" or WHOLE[name] == true then
        out[OUTSIDE[name] or name] = table.concat(words, " ")
      else
        out[name] = Syntax.quoted(words)
      end
    end
    return out
  end

  --- Gives `base` the variables for its programs and for `/env`, runs `body`, and takes what changed there.
  function outside<T>(self, body: function(): T): T
    local base = self.base
    if self.stale then
      self.given = self:environment()
      local vars: mut {string: Shells.Variable} = { IFS = { value = " \t\n", exported = false, fixed = false } }
      for name, value in pairs(self.given) do
        vars[name] = { value = value, exported = true, fixed = false }
      end
      base.vars = vars
      self.stale = false
    end
    local out: mut {T} = {}
    local ok, trouble = pcall(function() out[1] = body() end)
    for name, held in pairs(base.vars) do
      local value = held.value
      if held.exported and value ~= nil and value ~= self.given[name] then
        self:import(name, value)
      end
    end
    for name in pairs(self.given) do
      if base.vars[name] == nil then self:set(name, {}) end
    end
    if not ok then error(trouble, 0) end
    return Array.at(out, 1)
  end

  --- The words of `values`, with the files that patterns name in place of them.
  function globbed(self, values: {Value}): mut {Value}
    local out: mut {Value} = {}
    for _, value in ipairs(values) do
      if value is string and value:find(Syntax.WILD, 1, true) ~= nil then
        local plain = Syntax.plain(value)
        -- A `[` that no `]` closes is only itself.
        local wild = value:find("%z[*?]") ~= nil or value:find("%z%[.+%]") ~= nil
        local found: {string} = if wild then self.base:files(glob_of(value)) else {} end
        if #found == 0 then out[#out + 1] = plain end
        for _, name in ipairs(found) do
          out[#out + 1] = name
        end
      else
        out[#out + 1] = value
      end
    end
    return out
  end

  --- The values that `node` gives, and in `doors` the redirections that stand in it.
  function expand(self, node: Syntax.Node, doors?: mut {Door}): {Value}
    if node.kind == "word" then
      return { node.text }
    elseif node.kind == "block" then
      return { node }
    elseif node.kind == "list" or node.kind == "simple" then
      local out: mut {Value} = {}
      for _, part in ipairs(node.parts) do
        for _, value in ipairs(self:expand(part, doors)) do
          out[#out + 1] = value
        end
      end
      return out
    elseif node.kind == "joined" then
      return self:join(node, self:expand(node.left, doors), self:expand(node.right, doors))
    elseif node.kind == "given" then
      return self:give(node)
    elseif node.kind == "redirect" or node.kind == "copy" then
      if doors == nil then
        self:fail("bad redir", "`" .. Syntax.text(node) .. "`: a redirection cannot stand here")
      end
      return self:door(node, doors)
    end
    self:fail("bad assign", "`" .. Syntax.text(node) .. "`: an assignment cannot be a part of a pipe or run beside the shell; put it in a block")
  end

  --- `left^right`.
  function join(self, node: Syntax.Joined, left: {Value}, right: {Value}): {Value}
    if #left == 0 and #right == 0 then return {} end
    if #left == 0 or #right == 0 then
      self:fail("bad concatenation", "`" .. Syntax.text(node) .. "`: `" .. Syntax.text(if #left == 0 then node.left else node.right end) .. "` is an empty list, which cannot be joined to a word")
    end
    if #left > 1 and #right > 1 and #left ~= #right then
      self:fail("bad concatenation", "`" .. Syntax.text(node) .. "`: lists of " .. tostring(#left) .. " and " .. tostring(#right) .. " words cannot be joined")
    end
    local out: mut {Value} = {}
    for i = 1, math.max(#left, #right) do
      local one, other = left[if #left == 1 then 1 else i end], right[if #right == 1 then 1 else i end]
      if one ~= nil and other ~= nil then out[#out + 1] = text_of(one) .. text_of(other) end
    end
    return out
  end

  --- What `$`, `$#`, `$"`, `` ` `` and `"` give.
  function give(self, node: Syntax.Given): {Value}
    local of = self:expand(node.of)
    if node.op == "`" or node.op == "\"" then
      local text = self:capture(self:globbed(of))
      if node.op == "\"" then return { text } end
      local set = self:get("ifs")
      local marks = if #set == 0 then " \t\n\r" else table.concat(texts_of(set)) end
      return if marks == "" then { text } else cut(text, marks) end
    end
    local values: {Value}
    local first = of[1]
    if #of ~= 1 or first == nil or first == "" then
      self:fail("bad $ arg", "`" .. Syntax.text(node) .. "`: one name must follow `" .. node.op .. "`; the words that a command prints are `{command}")
    elseif first is string then
      values = self:get(Syntax.plain(first))
    else
      values = self:substitute(first)
    end
    if node.op == "$#" then return { tostring(#values) } end
    if node.op == "$\"" then return { table.concat(texts_of(values), " ") } end
    return values
  end

  --- What `${...}` gives.
  function substitute(self, block: Syntax.Block): {Value}
    local body = block.body
    if body == nil or body.kind ~= "simple" then
      self:fail("bad $ arg", "`$" .. Syntax.text(block) .. "`: `${ }` holds one command that gives words, as ${hd $x}")
    end
    local words = self:globbed(self:expand(body))
    local name = words[1]
    if name == nil or name == "" or not (name is string) then
      self:fail("bad $ arg", "`$" .. Syntax.text(block) .. "`: `${ }` holds one command that gives words, as ${hd $x}")
    end
    local held = self:get("sfn-" .. name)
    if #held > 0 then
      return self:apart(function(): {Value}
        self:own("result", {})
        local _ = self:run(in_place(held[1], words))
        return self:get("result")
      end)
    end
    local giver = self.givers[name]
    if giver == nil then
      local hint = ""
      if #words == 1 and #self:get(name) > 0 then
        hint = "; the variable is $" .. name
      elseif self:known(name) then
        hint = "; the words that a command prints are `" .. Syntax.text(block)
      end
      self:fail("builtin not found", "${" .. name .. "}: no such substitution" .. hint)
    end
    return giver(self, words)
  end

  --- Makes a redirection ready. One to a block is a pipe to a process that runs it, and gives the name of the pipe.
  function door(self, node: Syntax.Redirect | Syntax.Copy, doors: mut {Door}): {Value}
    if node.kind == "copy" then
      doors[#doors + 1] = { op = node.op, fd = node.fd, from = node.from }
      return {}
    end
    local words = self:globbed(self:expand(node.target))
    local first = words[1]
    if first == nil or #words > 1 then
      self:fail("bad redir", "`" .. Syntax.text(node) .. "`: a redirection takes one file, and this names " .. tostring(#words))
    end
    if first is string then
      doors[#doors + 1] = { op = node.op, fd = node.fd, file = first }
      return {}
    end
    if node.op ~= "<" and node.op ~= ">" then
      self:fail("bad redir", "`" .. Syntax.text(node) .. "`: only `<` and `>` take a block")
    end
    local reads = node.op == "<"
    local fd = 63
    for _, door in ipairs(doors) do
      if door.open ~= nil then fd = fd - 1 end
    end
    while self.base.fds[fd] ~= nil do fd = fd - 1 end
    local pipe = Flow.pipe()
    local theirs = node.fd or (if reads then 1 else 0 end)
    local inner = self.base:fork({ [theirs] = if reads then pipe.to else pipe.from end })
    local task = Poll.spawn(function()
      local _ = inner:finish(function(): integer
        return self:process(inner, function(child: Inferno): string return child:run({ first }) end)
      end)
    end)
    local own <const> = if reads then pipe.from else pipe.to end
    local function release(): Failure?
      own:drop()
      -- What it was to write is there once the command has ended, and what no one reads is not made.
      if reads then task:cancel() end
      local _, _ = task:join()
      return nil
    end
    local open = if own.input ~= nil then Flow.reader(own.input!, nil, release) else Flow.writer(own.output!, nil, release) end
    doors[#doors + 1] = { op = node.op, fd = fd, open = open }
    return { "/dev/fd/" .. tostring(fd) }
  end

  --- Runs `body` with `open` for the descriptor `fd`.
  function lend(self, fd: integer, open: Flow.Open, body: function(): string): string
    local base = self.base
    local before = base.fds[fd]
    base.fds[fd] = open
    local status = ""
    local ok, trouble = pcall(function()
      status = body()
      if open.output ~= nil then open.output!:flush() end
    end)
    if before == nil then base.fds[fd] = nil else base.fds[fd] = before end
    open:drop()
    if not ok then error(trouble, 0) end
    return status
  end

  --- Runs `body` behind `doors`, as a process of its own that shares the variables: `exit` ends it alone.
  function behind(self, doors: {Door}, body: function(): string, from?: integer): string
    if #doors == 0 then return body() end
    for i = from or 1, #doors do
      local door = doors[i]
      if door ~= nil and door.open ~= nil then
        return self:lend(door.fd or 63, door.open!, function(): string
          return self:behind(doors, body, i + 1)
        end)
      end
    end
    local redirects: mut {Plain.Redirect} = {}
    for _, door in ipairs(doors) do
      if door.open ~= nil then continue end
      local name = if door.from ~= nil then tostring(door.from!) else door.file or "" end
      redirects[#redirects + 1] = {
        op = if door.from ~= nil then door.op:sub(1, 1) .. "&" else door.op end, fd = door.fd,
        target = { { kind = "text", text = name, quoted = true } },
      }
    end
    local status = ""
    local ran = false
    local code = self:outside(function(): integer
      return self.base:redirected(redirects, function(): integer
        ran = true
        status = contained(body)
        return 0
      end)
    end)
    if not ran then
      raise("bad redir", true)
    end
    return if status == "" and code ~= 0 then tostring(code) else status end
  end

  --- What the block or command `words` prints.
  function capture(self, words: {Value}): string
    local parts: mut {string} = {}
    self.base:writes(1):flush()
    local open = Flow.writer(Flow.output(function(text: string): (true) | (nil, Failure)
      parts[#parts + 1] = text
      return true
    end))
    self.status = self:lend(1, open, function(): string
      return contained(function(): string return self:run(words) end)
    end)
    -- No word can hold a zero byte.
    return (table.concat(parts):gsub("%z", ""))
  end

  --- Runs `body` in a copy of this shell whose descriptors are those of `base`: its status as a number. `ended` hears it as
  --- text.
  function process(self, base: Shells.Shell, body: function(Inferno): string, ended?: function(string)): integer
    local scopes: mut {Scope} = {}
    local at: Scope? = self.scope
    while at ~= nil do
      scopes[#scopes + 1] = at
      at = at.parent
    end
    local scope: Scope? = nil
    for i = #scopes, 1, -1 do
      local from = Array.at(scopes, i)
      local vars: mut {string: Variable} = {}
      for name, held in pairs(from.vars) do
        vars[name] = { value = held.value, raw = held.raw }
      end
      local options: mut {string: boolean} = {}
      for letter, on in pairs(from.options) do
        options[letter] = on
      end
      scope = { vars = vars, parent = scope, options = options }
    end
    local child: Inferno = {
      base = base, commands = self.commands, givers = self.givers, scope = scope or self.scope, status = self.status, given = {}, stale = true, forked = false,
    }
    local status = ""
    local ok, trouble = pcall(function()
      status = contained(function(): string return body(child) end)
    end)
    if not ok then
      if not (trouble is Raised) then error(trouble, 0) end
      status = trouble.name
    end
    if ended ~= nil then ended(status) end
    return code_of(status)
  end

  --- Runs `node` and gives its status.
  function walk(self, node?: Syntax.Node): string
    Flow.breathe()
    if node == nil then return "" end
    if node.kind == "sequence" then
      local status = ""
      for i, part in ipairs(node.parts) do
        status = self:walk(part)
        self.status = status
        if status ~= "" and i < #node.parts then self:checked(status) end
      end
      return status
    elseif node.kind == "assign" then
      self:assign(node)
      return ""
    elseif node.kind == "pipe" then
      return self:pipeline(node)
    elseif node.kind == "beside" then
      local body = node.body
      self.base:beside(Syntax.text(body), function(inner: Shells.Shell): integer
        return self:process(inner, function(child: Inferno): string return child:walk(body) end)
      end)
      self:set("apid", { self.base:parameter("!") or "" })
      return ""
    end
    local doors: mut {Door} = {}
    local ok, trouble = pcall(function()
      local words = self:globbed(self:expand(node, doors))
      local ready <const> = doors
      doors = {}
      self.status = self:behind(ready, function(): string return self:run(words) end)
    end)
    -- A pipe to a block that a fault left unused.
    for _, door in ipairs(doors) do
      if door.open ~= nil then door.open!:drop() end
    end
    if not ok then error(trouble, 0) end
    return self.status
  end

  --- Ends the shell after a failure, where `flag e +` says so.
  function checked(self, status: string)
    if self.scope.options["e"] == true then raise(status, true) end
  end

  --- Sets the variables of `node`, and returns the value.
  function assign(self, node: Syntax.Assign): {Value}
    local value: {Value} = {}
    if node.value ~= nil then
      local from = node.value!
      if from.kind == "assign" then
        value = self:assign(from)
      else
        value = self:globbed(self:expand(from))
      end
    end
    local names = self:expand(node.name)
    if #names == 0 then
      self:fail("bad assign", "`" .. Syntax.text(node) .. "`: there is no name to assign to")
    end
    for i, one in ipairs(names) do
      local name = if one is string then Syntax.plain(one) else "" end
      if name == "" or name == "status" then
        self:fail("bad assign", "`" .. Syntax.text(node) .. "`: `" .. text_of(one) .. "` is no name of a variable")
      end
      -- The last name takes what is left.
      local part: mut {Value} = {}
      for j = i, if i == #names then #value else math.min(i, #value) end do
        local word = value[j]
        if word ~= nil then part[#part + 1] = word end
      end
      if node.own then self:own(name, part) else self:set(name, part) end
    end
    return value
  end

  function pipeline(self, node: Syntax.Pipe): string
    local stages: mut {Syntax.Node} = {}
    local between: mut {integer: Shells.Ends} = {}
    local at: Syntax.Node = node
    while at.kind == "pipe" do
      table.insert(stages, 1, at.right)
      -- Counted from the end until all are known.
      between[-#stages] = { writes = at.writes or 1, reads = at.reads or 0 }
      at = at.left
    end
    table.insert(stages, 1, at)
    local ends: mut {integer: Shells.Ends} = {}
    for i, one in pairs(between) do
      ends[#stages + i] = one
    end
    local statuses: mut {integer: string} = {}
    local failed = false
    local codes = self.base:joined(#stages, function(inner: Shells.Shell, i: integer): integer
      local stage = stages[i]
      return self:process(inner, function(child: Inferno): string return child:walk(stage) end, function(status: string)
        statuses[i] = status
      end)
    end, ends)
    local texts: mut {string} = {}
    for i = 1, #stages do
      local code = codes[i] or 1
      local status = statuses[i] or (if code == 0 then "" else tostring(code) end)
      if status ~= "" then failed = true end
      texts[i] = status
    end
    return if failed then table.concat(texts, "|") else "" end
  end

  --- Runs the command `words`: a block, a function, a command of the shell or a program.
  function run(self, words: {Value}): string
    local first = words[1]
    if first == nil or first == "" then return "" end
    if is_block(first) then return self:block(first, words) end
    local name = text_of(first)
    if self.scope.options["x"] == true then
      self.base:writes(1):flush()
      self.base:writes(2):write(Syntax.quoted(texts_of(words)) .. "\n")
      self.base:writes(2):flush()
    end
    local held = self:get("fn-" .. name)
    if #held > 0 then return self:run(in_place(held[1], words)) end
    local command = self.commands[name]
    if command ~= nil then return command(self, words) end
    return self:program(words)
  end

  --- Whether `name` is a command.
  function known(self, name: string): boolean
    return #self:get("fn-" .. name) > 0 or self.commands[name] ~= nil or self.base.builtins[name] ~= nil or self.base.applet(name) ~= nil
  end

  --- Runs one of cosmic's own commands, or a program.
  function program(self, words: {Value}): string
    local argv = texts_of(words)
    local name = argv[1] or ""
    local instead = INSTEAD[name]
    local code = self:outside(function(): integer
      local base = self.base
      if instead ~= nil and base.builtins[name] == nil and base.applet(name) == nil and base.session.find(name, base:get("PATH") or "", base.cwd, base.names) == nil then
        base:say(name .. ": this shell has no `" .. name .. "`; " .. instead)
        return 127
      end
      return base:invoke(argv, true)
    end)
    return if code == 0 then "" else tostring(code) end
  end

  --- Runs the block `first` with the arguments `words` has after it, and with variables of its own.
  function block(self, first: Value, words: {Value}): string
    local body: Syntax.Node?
    if first is string then
      local read = Syntax.read(first)
      if read.why ~= nil then
        self:fail("parse error", "`" .. String.cut(first, 60) .. "`: " .. read.why)
      end
      body = read.tree
      if body ~= nil and body.kind == "simple" and #body.parts == 1 then
        local only = Array.at(body.parts, 1)
        if only.kind == "block" then body = only.body end
      end
    else
      body = first.body
    end
    return self:apart(function(): string
      self:own("0", { first })
      self:own("*", Syntax.from(words, 2))
      return self:deeper(function(): string return self:walk(body) end)
    end)
  end

  --- Runs `body` as [`Shells.Shell.deeper`] does, and lets what it raises pass.
  function deeper(self, body: function(): string): string
    if self.base.calls > 2000 then self:fail("nested too deep", "commands are nested too deep") end
    local status = ""
    local fault: (function(): never)? = nil
    self.base:deeper(function()
      local ok, trouble = pcall(function() status = body() end)
      if not ok then fault = function(): never error(trouble, 0) end end
    end)
    if fault ~= nil then fault!() end
    return status
  end

  --- Every variable that is set.
  function variables(self): mut {string: boolean}
    local out: mut {string: boolean} = { status = true }
    local scope: Scope? = self.scope
    while scope ~= nil do
      for name in pairs(scope.vars) do
        out[name] = true
      end
      scope = scope.parent
    end
    return out
  end

  --- Says why the text that `name` holds cannot be read, and raises.
  function unread(self, name: string, line: integer, why: string): never
    self.base:say(name .. ":" .. tostring(line) .. ": syntax error: " .. why)
    self:fail("parse error", PAGE)
  end

  --- Runs the commands of `text`, which `name` holds, line by line.
  function commands_of(self, text: string, name: string): string
    local status = ""
    local at, line = 1, 1
    while at <= #text do
      local read = Syntax.read(text, at, line)
      if read.why ~= nil then self:unread(name, read.line, read.why) end
      at, line = read.next, read.line
      if read.tree ~= nil then
        status = self:walk(read.tree)
        self.status = status
        if status ~= "" and self.scope.options["e"] == true then break end
      end
    end
    return status
  end

  --- The same with variables of its own and the arguments `args`.
  function source(self, text: string, name: string, args: {Value}): string
    return self:apart(function(): string
      self:own("0", { name })
      self:own("*", args)
      return self:commands_of(text, name)
    end)
  end
end

local record Shell
  type Inferno = Inferno
  type Value = Value
  type Command = function(Inferno, {Value}): string
  type Giver = function(Inferno, {Value}): {Value}
  text: function(Value): string
  texts: function({Value}): mut {string}
  is_block: function(Value): boolean
  cut: function(string, string): {string}
  code: function(string): integer
  contained: function(function(): string): string
  raise: function(name: string, told?: boolean): never
  instead: {string: string}
end

Shell.text = text_of
Shell.texts = texts_of
Shell.is_block = is_block
Shell.cut = cut
Shell.code = code_of
Shell.contained = contained
Shell.raise = raise
Shell.instead = INSTEAD

--- What `trouble`, which a command raised, is the exception of; nil where it is none.
function Shell.raised(trouble: any): string?, boolean
  if trouble is Raised then return trouble.name, trouble.told end
  return nil, false
end

--- Ends the process, as `exit` does.
function Shell.exit(status: string): never
  local one: Ended = { status = status }
  error(one, 0)
end

--- A shell that runs its programs by `base`, whose variables it takes.
function Shell.new(base: Shells.Shell, commands: {string: Shell.Command}, givers: {string: Shell.Giver}): Shell.Inferno
  local shell: Inferno = {
    base = base, commands = commands, givers = givers, scope = { vars = {}, parent = nil, options = {} }, status = "", given = {}, stale = true, forked = false,
  }
  for name, held in pairs(base.vars) do
    local value = held.value
    -- `PATH` is `path` here, and `HOME` is `home`.
    local program_name = OUTSIDE[name]
    local hidden = program_name ~= nil and base.vars[program_name] ~= nil
    if held.exported and value ~= nil and not hidden then shell:import(name, value) end
  end
  return shell
end

return Shell
