--- The commands of Inferno's shell that are not programs: those of its modules `std`, `expr` and `string`, which are
--- always loaded, and the shell's own.

local Array = require("cosmic.array")
local Defer = require("cosmic.defer")
local Expr = require("internal.shell.inferno.expr")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Pattern = require("internal.shell.pattern")
local Shell = require("internal.shell.inferno.shell")
local Strings = require("internal.shell.inferno.strings")
local Syntax = require("internal.shell.inferno.syntax")

local type Inferno = Shell.Inferno
local type Value = Shell.Value

--- The modules that `load` takes, which are there without it. The commands of `test` are cosmic's `ftest` and `test`.
local MODULES <const>: {string: boolean} = { std = true, expr = true, string = true, test = true }

--- The words after a command's name, as text.
local function args_of(words: {Value}): mut {string}
  return Shell.texts(Syntax.from(words, 2))
end

--- The block `words[at]`, or ends the command with its usage.
local function block_at(shell: Inferno, words: {Value}, at: integer, usage: string): Value
  local block = words[at]
  if block == nil or not Shell.is_block(block) then shell:usage(usage) end
  return block
end

--- Runs `block` with the arguments of the block that this command is in.
local function run(shell: Inferno, block: Value): string
  local words: mut {Value} = { block }
  for _, one in ipairs(shell:get("*")) do
    words[#words + 1] = one
  end
  shell.status = shell:run(words)
  return shell.status
end

--- Runs `body` once more for as long as it returns true, also after `raise continue`, and ends at `raise break`.
local function loop(body: function(): boolean)
  local on = true
  while on do
    local ok, trouble = pcall(function() on = body() end)
    if not ok then
      local name, _ = Shell.raised(trouble)
      if name == "break" then return end
      if name ~= "continue" then error(trouble, 0) end
    end
  end
end

local IF <const> = "if {condition} {commands} [{condition} {commands}]... [{others}]"

local function if_command(shell: Inferno, words: {Value}): string
  if #words < 3 then shell:usage(IF) end
  for i = 2, #words do
    if not Shell.is_block(Array.at(words, i)) then
      shell:usage(IF .. "; `" .. Shell.text(Array.at(words, i)) .. "` is no block")
    end
  end
  local i = 2
  while i < #words do
    if run(shell, Array.at(words, i)) == "" then return run(shell, Array.at(words, i + 1)) end
    i = i + 2
  end
  return if i == #words then run(shell, Array.at(words, i)) else shell.status end
end

local function for_command(shell: Inferno, words: {Value}): string
  local usage = "for name in [word...] {commands}"
  local name = Shell.text(words[2] or "")
  if #words < 4 or name == "" or words[3] ~= "in" then shell:usage(usage) end
  local block = block_at(shell, words, #words, usage)
  local status = ""
  local i = 3
  loop(function(): boolean
    i = i + 1
    if i >= #words then return false end
    shell:own(name, { Array.at(words, i) })
    status = run(shell, block)
    return true
  end)
  return status
end

local function while_command(shell: Inferno, words: {Value}): string
  local usage = "while {condition} {commands}"
  if #words ~= 3 then shell:usage(usage) end
  local condition, block = block_at(shell, words, 2, usage), block_at(shell, words, 3, usage)
  local status = ""
  loop(function(): boolean
    if run(shell, condition) ~= "" then return false end
    status = run(shell, block)
    return true
  end)
  return status
end

local function apply(shell: Inferno, words: {Value}): string
  local block = block_at(shell, words, 2, "apply {commands} [word...]")
  local status = ""
  local i = 2
  loop(function(): boolean
    i = i + 1
    local word = words[i]
    if word == nil then return false end
    status = shell:run({ block, word })
    shell.status = status
    return true
  end)
  return status
end

--- The next text of `input` up to one of the characters `marks`; nil at the end.
local function piece(input: Flow.Input, marks: string): string?
  if #marks == 1 then
    local text = input:upto(marks)
    return if text == false then nil else text end
  end
  local parts: mut {string} = {}
  while true do
    local text = input:read()
    if text == false then return if #parts > 0 then table.concat(parts) else nil end end
    for i = 1, #text do
      if marks:find(text:sub(i, i), 1, true) ~= nil then
        parts[#parts + 1] = text:sub(1, i - 1)
        input:back(text:sub(i + 1))
        return table.concat(parts)
      end
    end
    parts[#parts + 1] = text
  end
end

local function getlines(shell: Inferno, words: {Value}): string
  local usage = "getlines [separators] {commands}"
  local marks = if #words == 3 then Shell.text(Array.at(words, 2)) else "\n" end
  if #words < 2 or #words > 3 or marks == "" then shell:usage(usage) end
  local block = block_at(shell, words, #words, usage)
  local input = shell.base:reads()
  local status = ""
  shell:apart(function(): string
    loop(function(): boolean
      shell.base:writes(1):flush()
      local line = piece(input, marks)
      if line == nil then return false end
      shell:own("line", { (line:gsub("%z", "")) })
      status = run(shell, block)
      return true
    end)
    return ""
  end)
  return status
end

--- `and` and `or`: runs blocks until one's success is not `on`.
local function chain(name: string, on: boolean): Shell.Command
  return function(shell: Inferno, words: {Value}): string
    local status = ""
    for i = 2, #words do
      status = run(shell, block_at(shell, words, i, name .. " [{commands}...]"))
      if (status == "") ~= on then return status end
    end
    return status
  end
end

local function rescue(shell: Inferno, words: {Value}): string
  local usage = "rescue pattern {commands after a fault} {commands}"
  if #words ~= 4 then shell:usage(usage) end
  local pattern = Shell.text(Array.at(words, 2))
  local handler, block = block_at(shell, words, 3, usage), block_at(shell, words, 4, usage)
  local status = ""
  local ok, trouble = pcall(function() status = run(shell, block) end)
  if ok then return status end
  local name, _ = Shell.raised(trouble)
  local start = pattern:match("^(.*)%*$")
  if name == nil or not (name == pattern or (start ~= nil and name:sub(1, #start) == start)) then
    error(trouble, 0)
  end
  shell.status = name
  return shell:apart(function(): string
    shell:own("exception", { name })
    return run(shell, handler)
  end)
end

local function raise(shell: Inferno, words: {Value}): string
  local name = words[2] or shell:get("exception")[1]
  if name == nil or Shell.text(name) == "" then
    shell:fail("bad raise context", "raise: name the exception, as in raise broken")
  end
  Shell.raise(Shell.text(name))
end

--- `fn` and `subfn`: gives names a block, which the variables with `prefix` before the names hold, or takes it away.
local function names_block(title: string, prefix: string): Shell.Command
  return function(shell: Inferno, words: {Value}): string
    local last = words[#words]
    if #words < 2 or last == nil then shell:usage(title .. " name... [{commands}]") end
    local block: {Value} = if Shell.is_block(last) then { last } else {} end
    local count = if #block > 0 then #words - 1 else #words end
    if count < 2 then shell:usage(title .. " name... [{commands}]") end
    for i = 2, count do
      local name = Array.at(words, i)
      if Shell.is_block(name) then
        shell:usage(title .. " name... [{commands}]; a function takes its arguments as $1, $2 and $*, and has one block")
      end
      shell:set(prefix .. Shell.text(name), block)
    end
    return ""
  end
end

local function match(_: Inferno, words: {Value}): string
  local texts = args_of(words)
  local value = texts[1]
  if value == nil then
    -- An empty list gives no word to compare.
    return "no match"
  end
  for i = 2, #texts do
    -- Only `^` turns a class around here.
    if Pattern.matches(Array.at(texts, i):gsub("%[!", "[\\!"), value) then return "" end
  end
  return "no match"
end

local function flag(shell: Inferno, words: {Value}): string
  local name, sign = Shell.text(words[2] or ""), Shell.text(words[3] or "")
  if name:find("^[exv]$") == nil or sign:find("^[+-]?$") == nil or #words > 3 then
    shell:usage("flag e|x [+|-]")
  end
  -- Faults are always said, so `v` is always on.
  if sign == "" then
    return if name == "v" or shell.scope.options[name] == true then "" else "not set" end
  end
  shell.scope.options[name] = sign == "+"
  return ""
end

local function whatis(shell: Inferno, words: {Value}): string
  local out = shell.base:writes(1)
  local status = ""
  for i = 2, #words do
    local word = Array.at(words, i)
    if Shell.is_block(word) then
      out:write(Shell.text(word) .. "\n")
      continue
    end
    local name = Shell.text(word)
    local found = false
    local function say(text: string)
      out:write(text .. "\n")
      found = true
    end
    local value = shell:get(name)
    if #value > 0 then
      local texts: mut {string} = {}
      for j, one in ipairs(value) do
        texts[j] = if one is string then Syntax.quote(one) else Shell.text(one) end
      end
      say(Syntax.quote(name) .. "=" .. (if #texts == 1 then texts[1]! else "(" .. table.concat(texts, " ") .. ")" end))
    end
    local given = shell:get("sfn-" .. name)[1]
    if given ~= nil then
      say("subfn " .. name .. " " .. Shell.text(given))
    elseif shell.givers[name] ~= nil then
      say("${" .. name .. "}")
    end
    local body = shell:get("fn-" .. name)[1]
    local at: string? = nil
    if body ~= nil then
      say("fn " .. name .. " " .. Shell.text(body))
    elseif shell.commands[name] ~= nil or shell.base.builtins[name] ~= nil or shell.base.applet(name) ~= nil then
      say("builtin " .. name)
    elseif name:find("/", 1, true) ~= nil then
      local there, _ = Fs.stat(shell.base:place(name))
      if there ~= nil and there.kind == "file" then at = name end
    else
      at = shell.base.session.find(name, Shell.text(shell:get("PATH")[1] or ""), shell.base.cwd, shell.base.names)
    end
    if at ~= nil then say(at) end
    if not found then
      shell.base:say(name .. ": not found")
      status = "not found"
    end
  end
  return status
end

--- `read`: prints one line of the input, which `-s` does not show while it is typed.
local function read(shell: Inferno, words: {Value}): string
  local texts = args_of(words)
  if #texts > 1 or (texts[1] ~= nil and texts[1] ~= "-s") then
    shell:usage("read [-s]; it prints a line of its input, as in x=\"{read}")
  end
  local reads = shell.base.builtins["read"]
  if reads == nil then return "not found" end
  local base = shell.base
  local argv: mut {string} = { "read", "-r" }
  if texts[1] ~= nil then argv[#argv + 1] = "-s" end
  argv[#argv + 1] = "REPLY"
  local code = base:invoke(argv, true)
  local held = base.vars["REPLY"]
  local line = if held ~= nil then held.value or "" else "" end
  base.vars["REPLY"] = nil
  if code ~= 0 and line == "" then return "eof" end
  base:writes(1):write(line .. "\n")
  return ""
end

local function load_modules(shell: Inferno, words: {Value}): string
  for _, name in ipairs(args_of(words)) do
    if MODULES[name] ~= true then
      shell:fail("bad module", "load " .. name .. ": there is no such module; std, expr and string are always loaded")
    end
  end
  return ""
end

--- Runs a file of commands in this shell.
local function run_file(shell: Inferno, words: {Value}): string
  local name = Shell.text(words[2] or "")
  if name == "" then shell:usage("run file [word...]") end
  local place = shell:outside(function(): string return shell.base:place(name) end)
  local text, why = Fs.read(place)
  if text == nil then
    shell.base:say(name .. ": " .. why.message)
    return "bad script path"
  end
  local status = ""
  local ok, trouble = pcall(function() status = shell:source(text, name, Syntax.from(words, 3)) end)
  if ok then return status end
  local raised, _ = Shell.raised(trouble)
  if raised == nil then error(trouble, 0) end
  return raised
end

local COMMANDS <const>: {string: Shell.Command} = {
  ["if"] = if_command, ["for"] = for_command, ["while"] = while_command, apply = apply, getlines = getlines,
  ["and"] = chain("and", true), ["or"] = chain("or", false), rescue = rescue, raise = raise,
  fn = names_block("fn", "fn-"), subfn = names_block("subfn", "sfn-"),
  ["~"] = match, flag = flag, whatis = whatis, read = read, load = load_modules, run = run_file,
  ["!"] = function(shell: Inferno, words: {Value}): string
    return if shell:run(Syntax.from(words, 2)) == "" then "false" else "" end
  end,
  pctl = function(shell: Inferno, words: {Value}): string
    if #words ~= 2 or words[2] ~= "forkns" then shell:usage("pctl forkns") end
    shell.forked = true
    return ""
  end,
  ["@"] = function(shell: Inferno, words: {Value}): string
    local base = shell.base
    local names, cwd, forked = base.names, base.cwd, shell.forked
    shell.forked = false
    local _ <close> = Defer.new(function()
      -- The mounts and the directory that it changed were its own.
      if shell.forked then
        base.names = names
        if base.cwd ~= cwd then
          base.cwd = cwd
          local _ = shell:outside(function(): boolean
            base:export("PWD", cwd)
            return true
          end)
        end
      end
      shell.forked = forked
    end)
    return Shell.contained(function(): string return shell:run(Syntax.from(words, 2)) end)
  end,
  no = function(_: Inferno, words: {Value}): string return if #words > 1 then "yes" else "" end end,
  status = function(_: Inferno, words: {Value}): string return Shell.text(words[2] or "") end,
  exit = function(_: Inferno, words: {Value}): string
    local status = Shell.text(words[2] or "")
    Shell.exit(if status == "0" then "" else status end)
  end,
  builtin = function(shell: Inferno, words: {Value}): string
    local rest = Syntax.from(words, 2)
    local first = rest[1]
    if first == nil then shell:usage("builtin command [word...]") end
    local command = shell.commands[Shell.text(first)]
    return if command ~= nil then command(shell, rest) else shell:program(rest) end
  end,
  ntest = function(shell: Inferno, words: {Value}): string
    local value = Expr.number(Shell.text(words[2] or ""))
    if #words ~= 2 or value == nil then shell:usage("ntest number") end
    return if value == 0 then "false" else "" end
  end,
  ftest = function(shell: Inferno, words: {Value}): string
    local texts = args_of(words)
    if #texts ~= 2 or Array.at(texts, 1):find("^%-[fdrwxest]$") == nil then
      shell:usage("ftest -f|-d|-r|-w|-x|-e|-s file")
    end
    return if shell:program({ "test", Array.at(texts, 1), Array.at(texts, 2) }) == "" then "" else "false" end
  end,
}

local GIVERS <const>: {string: Shell.Giver} = {
  hd = function(_: Inferno, words: {Value}): {Value}
    local first = words[2]
    return if first ~= nil then { first } else {} end
  end,
  tl = function(_: Inferno, words: {Value}): {Value} return Syntax.from(words, 3) end,
  index = function(shell: Inferno, words: {Value}): {Value}
    local at = Expr.number(Shell.text(words[2] or ""))
    if at == nil then shell:usage("${index number [word...]}; the first word is 1") end
    local one = if at > 0 then words[at + 2] else nil end
    return if one ~= nil then { one } else {} end
  end,
  split = function(shell: Inferno, words: {Value}): {Value}
    local texts = args_of(words)
    if #texts < 1 or #texts > 2 then
      shell:usage("${split [separators] word}; \"{command} gives all that a command prints as one word")
    end
    if #texts == 2 then return Shell.cut(Array.at(texts, 2), Array.at(texts, 1)) end
    local marks = table.concat(Shell.texts(shell:get("ifs")))
    return Shell.cut(texts[1] or "", if marks == "" then " \t\n\r" else marks end)
  end,
  join = function(shell: Inferno, words: {Value}): {Value}
    local texts = args_of(words)
    local mark = table.remove(texts, 1)
    if mark == nil then shell:usage("${join separator [word...]}") end
    return { table.concat(texts, mark) }
  end,
  pid = function(shell: Inferno, _: {Value}): {Value} return { tostring(shell.base.pid) } end,
  parse = function(shell: Inferno, words: {Value}): {Value}
    local text = Shell.text(words[2] or "")
    if #words ~= 2 or text:sub(1, 1) ~= "{" then shell:usage("${parse block}") end
    local read_block = Syntax.read(text)
    if read_block.why ~= nil then shell:fail("parse error", "parse: " .. read_block.why) end
    return { Syntax.text(read_block.tree) }
  end,
  env = function(shell: Inferno, _: {Value}): {Value}
    local names: mut {string} = {}
    local seen: mut {string: boolean} = {}
    local scope = shell.scope
    while true do
      for name, held in pairs(scope.vars) do
        if seen[name] ~= true and #held.value > 0 then names[#names + 1] = name end
        seen[name] = true
      end
      if scope.parent == nil then break end
      scope = scope.parent!
    end
    table.sort(names)
    return names
  end,
  loaded = function(_: Inferno, _: {Value}): {Value} return { "std", "expr", "string" } end,
  quote = function(_: Inferno, words: {Value}): {Value} return { Syntax.quoted(args_of(words)) } end,
  bquote = function(_: Inferno, words: {Value}): {Value}
    local texts: mut {string} = {}
    for i, word in ipairs(Syntax.from(words, 2)) do
      texts[i] = if word is string then Syntax.quote(word) else Shell.text(word) end
    end
    return { table.concat(texts, " ") }
  end,
  unquote = function(shell: Inferno, words: {Value}): {Value}
    if #words ~= 2 then shell:usage("${unquote word}") end
    return Syntax.unquoted(Shell.text(Array.at(words, 2)))
  end,
  expr = function(shell: Inferno, words: {Value}): {Value}
    local values, why = Expr.value(args_of(words))
    if values == nil then shell:fail("usage", why) end
    return values
  end,
}

local record Std
  commands: {string: Shell.Command}
  givers: {string: Shell.Giver}
end

local commands: mut {string: Shell.Command} = {}
local givers: mut {string: Shell.Giver} = {}
for name, command in pairs(COMMANDS) do
  commands[name] = command
end
for name, giver in pairs(GIVERS) do
  givers[name] = giver
end
for name, one in pairs(Strings.givers) do
  givers[name] = function(shell: Inferno, words: {Value}): {Value}
    local texts = args_of(words)
    local out: {string}? = nil
    if one.count == nil or one.count == #texts then out = one.give(texts) end
    if out == nil then
      local hint = if name == "len" and #texts ~= 1 then "; $#name is the count of a list" else "" end
      shell:usage("${" .. one.usage .. "}" .. hint)
    end
    return out
  end
end
for name, test in pairs(Strings.tests) do
  commands[name] = function(shell: Inferno, words: {Value}): string
    local texts = args_of(words)
    if #texts ~= 2 then
      shell:usage(name .. (if name == "in" then " character class" else " start word" end))
    end
    return if test(Array.at(texts, 1), Array.at(texts, 2)) then "" else "false" end
  end
end

Std.commands = commands
Std.givers = givers

return Std
