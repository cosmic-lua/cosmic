--- `cosmic sh --inferno`: a run of Inferno's shell, from its line to the status it ends with.
--- @tree

local Builtins = require("internal.shell.builtins")
local Commands = require("internal.shell.command")
local Complete = require("internal.shell.complete")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Help = require("internal.shell.help")
local Page = require("internal.shell.inferno.page")
local Proc = require("cosmic.proc")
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
    --- Whether to prompt for commands from an input that is no terminal.
    mut prompts: boolean
    --- The place of the first word that is the script's.
    mut slot?: integer
  end
end

--- The commands that act on the shell itself, of those that `cosmic sh` has, which mean the same here.
local SHARED <const> = "echo printf cd pwd test [ true false umask ulimit bind mount unmount ns jobs wait fg kill time read"

--- Reads the words after `--inferno`; nil and why they are refused.
function Run.line(words: {string}): (Run.Line) | (nil, string)
  local line: Run.Line = { args = {}, ends = false, prints = false, prompts = false }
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
      elseif letter == "i" then
        line.prompts = true
      else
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
  out["help"] = function(shell: Shells.Shell, command: Commands.Command): integer
    local name = command.args[1]
    if name == nil then
      command.out:write(Page.text .. "\n")
    elseif Std.commands[name] ~= nil or Std.givers[name] ~= nil or out[name] ~= nil then
      command.out:write(name .. " is a command of the shell itself: `help` describes the language\n")
      return 0
    end
    return Help.run(shell, command)
  end
  return out
end

--- Has `body` run, and gives its status, also where an exception ended it, which is said.
local function rescued(base: Shells.Shell, body: function(): string): string
  local status = ""
  local ok, trouble = pcall(function() status = body() end)
  if ok then return status end
  local raised, told = Shell.raised(trouble)
  if raised == nil then error(trouble, 0) end
  if not told then base:say("nothing rescued the exception `" .. raised .. "`") end
  return raised
end

--- The language at a prompt of `base`.
function Run.language(base: Shells.Shell, line: Run.Line): Session.Language
  local shell = Shell.new(base, Std.commands, Std.givers)
  shell:push()
  shell:own("0", { "inferno" })
  shell:own("*", line.args)
  shell.scope.options["e"] = line.ends
  shell.scope.options["x"] = line.prints
  local function run(body: function(): string)
    local ended = true
    local status = "interrupted"
    local ok, trouble = pcall(function()
      status = Shell.contained(function(): string
        local got = rescued(base, body)
        ended = false
        return got
      end)
    end)
    shell.status = status
    if not ok then error(trouble, 0) end
    if ended or (status ~= "" and shell.scope.options["e"] == true) then
      Flow.leave(Shell.code(status))
    end
    base.status = Shell.code(status)
  end
  return {
    begin = function()
      local home = shell:get("home")[1]
      if home == nil then return end
      local name = Shell.text(home) .. "/lib/profile"
      local text, _ = Fs.read(name)
      if text ~= nil then run(function(): string return shell:commands_of(text, name) end) end
    end,
    prompt = function(more: boolean): string
      local signs = Shell.texts(shell:get("prompt"))
      if #signs == 0 then signs = { "; " } end
      return signs[if more then 2 else 1 end] or ""
    end,
    read = function(text: string): Session.Entry
      local read = Syntax.read(text)
      if read.more then return { more = true, why = read.why } end
      if read.why ~= nil then
        return { more = false, why = read.why .. "; `help` describes the language" }
      end
      return {
        more = false, run = function()
          run(function(): string
            return shell:commands_of(text, "stdin")
          end)
        end,
      }
    end,
    words = function(text: string): Complete.Answer
      return shell:outside(function(): Complete.Answer
        local commands: mut {string: boolean} = {}
        local gives = text:find("%${[^%s{}]*$") ~= nil
        for name in pairs(Std.givers) do
          if gives then commands[name] = true end
        end
        for name in pairs(Std.commands) do
          if not gives then commands[name] = true end
        end
        local variables = shell:variables()
        for name in pairs(variables) do
          local made = name:match("^fn%-(.*)$")
          if made ~= nil then commands[made] = true end
        end
        return Complete.words(base, text, { commands = commands, variables = variables, quote = Syntax.quote })
      end)
    end,
  }
end

--- Runs what `line` asks for by `base`, and gives its status.
function Run.start(base: Shells.Shell, line: Run.Line): integer
  local shell = Shell.new(base, Std.commands, Std.givers)
  shell.scope.options["e"] = line.ends
  shell.scope.options["x"] = line.prints
  local status = rescued(base, function(): string
    return Shell.contained(function(): string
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
  return Shell.code(status)
end

--- Runs what `line` asks for as this process.
function Run.run(line: Run.Line): integer
  local typed = line.text == nil and line.file == nil
  if typed and (line.prompts or (Proc.tty(Fs.stdin.fd) and Proc.tty(Fs.stderr.fd))) then
    return Session.run({
      name = "inferno", args = {}, interactive = true, options = {}, builtins = Run.builtins(),
      language = function(base: Shells.Shell): Session.Language return Run.language(base, line) end,
    })
  end
  return Session.run({
    name = "inferno", args = {}, interactive = false, options = {}, builtins = Run.builtins(),
    body = function(base: Shells.Shell): integer return Run.start(base, line) end,
  })
end

return Run
