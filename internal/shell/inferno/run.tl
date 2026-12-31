--- `cosmic inferno`: a run of Inferno's shell, from its line to the status it ends with.
--- @tree

local Builtins = require("internal.shell.builtins")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Session = require("internal.shell.session")
local Shell = require("internal.shell.inferno.shell")
local Std = require("internal.shell.inferno.std")
local Syntax = require("internal.shell.inferno.syntax")
local type Shells = require("internal.shell.shell")

local record Run
  --- What the line asks for.
  record Line
    --- The commands of `-c`.
    mut text?: string
    --- The file of commands; nil with `-c`, or where they come from the input.
    mut file?: string
    mut args: {string}
    --- Whether to end at the first command that fails, and to print each before it runs.
    mut ends: boolean
    mut prints: boolean
    --- The place of the first word that is the script's.
    mut slot?: integer
  end
end

--- The commands that act on the shell itself, of those that `cosmic sh` has, which mean the same here.
local SHARED <const> = "echo printf cd pwd test [ true false umask ulimit jobs wait fg kill time read"

--- Reads the words after `inferno`; nil and why they are refused.
function Run.line(words: {string}): (Run.Line) | (nil, string)
  local line: Run.Line = { args = {}, ends = false, prints = false }
  local at = 1
  while true do
    local letters = (words[at] or ""):match("^%-(.+)$")
    if letters == nil then break end
    at = at + 1
    if letters == "-" then break end
    for i = 1, #letters do
      local letter = letters:sub(i, i)
      if letter == "c" then
        local rest = letters:sub(i + 1)
        if rest == "" then
          rest = words[at] or ""
          if words[at] == nil then return nil, "-c takes commands" end
          at = at + 1
        end
        line.text = rest
        break
      elseif letter == "e" then
        line.ends = true
      elseif letter == "x" then
        line.prints = true
      elseif letter ~= "v" and letter ~= "n" then
        -- Faults are always said, and no namespace is shared with another program: `v` and `n` change nothing.
        return nil, "no option -" .. letter
      end
    end
    if line.text ~= nil then break end
  end
  if words[at] ~= nil then line.slot = at end
  if line.text == nil and words[at] ~= nil then
    if words[at] ~= "-" then line.file = words[at] end
    at = at + 1
  end
  line.args = Syntax.from(words, at)
  return line
end

--- The commands that a shell of [`internal.shell.shell`] has when it runs programs for this one.
function Run.builtins(): {string: Shells.Builtin}
  local out: mut {string: Shells.Builtin} = {}
  for name in SHARED:gmatch("%S+") do
    local builtin = Builtins.table[name]
    if builtin ~= nil then out[name] = builtin end
  end
  return out
end

--- Runs what `line` asks for by `base`, and gives its status.
function Run.start(base: Shells.Shell, line: Run.Line): integer
  local shell = Shell.new(base, Std.commands, Std.givers)
  shell.scope.options["e"] = line.ends
  shell.scope.options["x"] = line.prints
  local status = ""
  local ok, trouble = pcall(function()
    status = Shell.contained(function(): string
      local text, name = line.text, "-c"
      if text == nil and line.file ~= nil then
        name = line.file!
        local held, why = Fs.read(base:place(name))
        if held == nil then Flow.leave(127, name .. ": " .. why.message) end
        text = held
      elseif text == nil then
        text, name = base:reads():all(), "stdin"
      end
      return shell:source(text, name, line.args)
    end)
  end)
  if not ok then
    local raised, told = Shell.raised(trouble)
    if raised == nil then error(trouble, 0) end
    if not told then base:say("nothing rescued the exception `" .. raised .. "`") end
    status = raised
  end
  return Shell.code(status)
end

--- Runs what `line` asks for as this process.
function Run.run(line: Run.Line): integer
  return Session.run({
    name = "inferno", args = {}, interactive = false, options = {}, builtins = Run.builtins(),
    body = function(base: Shells.Shell): integer return Run.start(base, line) end,
  })
end

return Run
