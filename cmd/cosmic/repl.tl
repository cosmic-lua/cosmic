--- `cosmic repl`: a prompt for Teal, over the sessions of [`internal.build.repl`]. This module reads the lines and prints
--- the answers; what an entry means is the session's.
---
--- The input is read a line at a time through the event loop and an entry is called from Lua alone, so a program in a
--- page, whose thread the page needs back, may wait here as anywhere in its main function.

local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Highlight = require("cosmic.highlight")
local LineEditor = require("internal.build.line_editor")
local Proc = require("cosmic.proc")
local Repl = require("internal.build.repl")
local Stream = require("cosmic.stream")
local TerminalText = require("internal.build.terminal_text")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where a run reads and writes: what a test stands in for.
  record Io is bare.Io
    --- The lines typed.
    lines: Stream.Lines
    --- Reads a line after the prompt it is given, in place of `lines`: a terminal that shows it as it is typed.
    read?: function(prompt: string): (LineEditor.Answer) | (nil, Failure)
    --- Colors Teal that is printed; nil leaves it plain.
    paint?: LineEditor.Paint
  end
  --- Reads entries from `io` until its end and returns the exit code. `prompt` says whether to print one, and `file`
  --- names a file whose text is the first entry.
  talk: function(io: Io, prompt: boolean, file?: string): integer
end

local HELP <const> = "Type Teal: an expression prints its value, a `local` stays for what follows. " ..
  "`:names` lists what you declared, `exit()` ends. Try `Json.encode({ 1, 2 })`.\n"

--- Whether `name` is among `names`, which the entries declared.
local function declared(names: {string}, name: string): boolean
  for _, one in ipairs(names) do
    if one == name then return true end
  end
  return false
end

function verb.talk(io: verb.Io, prompt: boolean, file?: string): integer
  local complain = bare.complainer("repl", io.err)
  local session, trouble = Repl.new()
  if session == nil then
    complain(trouble)
    return 5
  end
  if file ~= nil then
    local text, why = Fs.read(file)
    if text == nil then
      complain(tostring(why))
      return 5
    end
    -- A script's first line is for the kernel; its number stays.
    local answer = session:enter((text:gsub("^#!", "--")))
    if answer.outcome ~= "ran" then
      local words = if answer.outcome == "more" then "it is not whole" else answer.text end
      complain(file .. ": " .. words)
      return if answer.outcome == "raised" then 5 else 4 end
    end
  end
  local entry = ""
  local said = ""
  while true do
    -- What there is to print goes out in one place, before each read, so a reader that is gone ends the run.
    local ask = if not prompt then "" elseif entry == "" then "> " else "| " end
    local read = io.read
    if read == nil then said = said .. ask end
    if said ~= "" then
      local wrote, lost = io.out(said)
      if not wrote then
        complain(bare.lost(lost))
        return 5
      end
      said = ""
    end
    local line: (string | false)?
    local why: Failure?
    -- A line of a file or of a paste may be empty: only one that is typed gives an entry up.
    local pasted = not prompt
    if read ~= nil then
      local typed, lost = read(ask)
      if typed ~= nil and typed.outcome == "interrupted" then
        entry = ""
        continue
      end
      if typed ~= nil then
        line = if typed.outcome == "end" then false else typed.text end
        pasted = typed.pasted
      end
      why = lost
    else
      line, why = io.lines:next()
    end
    if line == nil then
      complain(tostring(why))
      return 5
    end
    if line == false then
      if entry ~= "" then complain("the input ends inside an entry, which did not run") end
      return 0
    end
    local command = if entry == "" then line:match("^%s*:(%a*)%s*$") else nil end
    -- The words that end other prompts end this one, where no entry gave them another meaning.
    local word = if entry == "" then line:match("^%s*(%a+)%s*$") or line:match("^%s*(%a+)%s*%(%s*%)%s*$") else nil end
    if command == "quit" or command == "q" or ((word == "exit" or word == "quit") and not declared(session:names(), word)) then
      return 0
    end
    if command == "names" then
      said = table.concat(session:names(), " ") .. "\n"
    elseif command ~= nil then
      said = HELP
    elseif entry ~= "" and not pasted and line:find("%S") == nil then
      entry = ""
    else
      local text = entry .. line
      local answer = session:enter(text)
      entry = if answer.outcome == "more" then text .. "\n" else "" end
      if answer.outcome == "ran" then
        local shown = TerminalText.lines(answer.text)
        local paint = io.paint
        if shown ~= "" then said = (if paint ~= nil then paint(shown) else shown end) .. "\n" end
      elseif answer.outcome ~= "more" then
        io.err(TerminalText.lines(answer.text))
      end
    end
  end
end

--- Whether the terminal `fd` is one whose modes can be set.
local function has_modes(fd: integer): boolean
  local modes, _ = sys.tcgetattr(fd)
  return modes ~= nil
end

verb.spec = {
  name = "repl",
  parsed = function(read: verb_spec.Read): integer
    local file = read.line.words[1]
    local keyed = Proc.tty(Fs.stdin.fd)
    local prompt = read.line.set["--prompt"] == true or keyed
    local color = Proc.color(Fs.stdout.fd)
    local function paint(text: string): string
      return if color then Highlight.terminal(text, "teal") else text end
    end
    local read_line: (function(ask: string): (LineEditor.Answer) | (nil, Failure))?
    -- In a page the line is typed in a field of the page's own, and there is no state of a terminal to change.
    if keyed and Proc.tty(Fs.stdout.fd) and Env.get("TERM") ~= "dumb" and has_modes(Fs.stdin.fd) then
      local history: LineEditor.History = { lines = {}, ahead = "" }
      read_line = function(ask: string): (LineEditor.Answer) | (nil, Failure)
        return LineEditor.read(Fs.stdin.fd, Fs.stdout.fd, ask, paint, history)
      end
    end
    local io: verb.Io = {
      out = bare.out,
      err = bare.err,
      lines = Stream.lines(Stream.from_fd(Fs.stdin.fd)),
      read = read_line,
      paint = paint,
    }
    return verb.talk(io, prompt, file)
  end,
  bare = true,
  exits = "`repl` prints the values its entries gave and exits 0 at the end of its input, 4 when the checker refuses `file`, " ..
    "5 when it cannot read or run it, and 2 on a line it refuses.",
  passthrough = "it reads entries until its input ends",
  guide = "none: `cosmic help repl` says all of it",
  tests = { "cmd.cosmic.repl_test", "internal.build.line_editor_test" },
}

return verb
