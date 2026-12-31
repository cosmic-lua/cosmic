--- Runs a transcript of the shell, for its tests: lines as a terminal shows them, and what each command must print.
---
--- A command begins with `$ ` and goes on after `> `. What follows is what it prints, both streams in their order, and
--- `[3]` at the end where its status is 3 and not 0. Each command has a shell and an empty directory of its own.
--- The blanks at the end of a line do not count.

local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Session = require("internal.shell.session")
local type Failure = require("cosmic.failure")
local type Shells = require("internal.shell.shell")

local record Transcript
  --- Makes the files that the transcripts of commands start with.
  FILES: string

  --- A language that is not that of `cosmic sh`.
  record Language
    --- What stands before its messages.
    name: string
    builtins: {string: Shells.Builtin}
    --- Runs a text in a shell, and gives the status.
    run: function(Shells.Shell, string): integer
  end
end

Transcript.FILES = [[printf "one two\nthree four five\n\nOne\nten\t11\n" > a; printf "b 2\na 10\nc 1\na 9\n" > n; printf "x:y:z\n1:2:3\n" > c; echo in > d/f; echo sub > d/g.txt; seq 1 20 > s; ]]

--- What `text` prints and its status, run in `dir`.
local function run(text: string, dir: string, language: Transcript.Language?): string
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local status = 0
  Poll.run(function()
    local shell = Session.new({
      name = if language ~= nil then language.name else "sh" end, args = { "A", "B C" }, interactive = false, options = {},
      builtins = if language ~= nil then language.builtins else nil end,
      apart = {
        cwd = dir, vars = { HOME = "/home/t", PATH = "/usr/bin:/bin", TMPDIR = Fs.temp_dir(), TZ = "UTC", USER = "t" },
        fds = { [0] = Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
      },
    })
    status = shell:finish(function(): integer
      return if language ~= nil then language.run(shell, text) else shell:source(text) end
    end)
  end)
  local whole = table.concat(out):gsub(dir:gsub("%p", "%%%0"), "DIR")
  if whole ~= "" and whole:sub(-1) ~= "\n" then whole = whole .. "%\n" end
  return if status == 0 then whole else whole .. "[" .. tostring(status) .. "]\n" end
end

--- `text` with what its commands print now, each after the commands of `setup`; equal to `text` where they do as it says.
function Transcript.play(text: string, setup: string, language?: Transcript.Language): string
  local out: mut {string} = {}
  local command: string? = nil
  -- Only what follows a command at once goes on with it: `diff` prints lines that begin with `>`.
  local going = false
  local function finish()
    if command == nil then return end
    local dir = assert(Fs.mkdtemp("shell"))
    if setup ~= "" then assert(Fs.mkdirs(dir .. "/d")) end
    local printed = run(setup .. command!, dir, language)
    out[#out + 1] = printed
    local _, _ = Fs.remove_tree(dir)
    command = nil
  end
  for line in text:gmatch("([^\n]*)\n") do
    local first, more = line:match("^%$ (.*)$"), if going then line:match("^> ?(.*)$") else nil end
    if first ~= nil then
      finish()
      command = first
    elseif more ~= nil and command ~= nil then
      command = command! .. "\n" .. more
    end
    going = first ~= nil or more ~= nil
    if going then out[#out + 1] = line .. "\n" end
  end
  finish()
  return table.concat(out)
end

--- Holds that the commands of `text` do as it says, each after those of `setup`.
function Transcript.holds(text: string, setup: string, language?: Transcript.Language)
  -- `cosmic fix` takes the blanks at the end of a line away, in a transcript too.
  local wants, now = text:gsub("[ \t]+\n", "\n"), Transcript.play(text, setup, language):gsub("[ \t]+\n", "\n")
  if now == wants then return end
  -- The first line that differs says enough, beside the command it is of.
  local wanted = wants:gmatch("([^\n]*)\n")
  local command = ""
  for line in now:gmatch("([^\n]*)\n") do
    local want = wanted()
    if line:sub(1, 2) == "$ " then command = line end
    if want ~= line then
      error(command .. "\n  must print: " .. tostring(want) .. "\n  prints:     " .. line, 2)
    end
  end
  error(command .. " prints fewer lines than expected", 2)
end

return Transcript
