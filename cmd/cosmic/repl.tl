--- `cosmic repl`: a prompt for Teal, over the sessions of [`internal.build.repl`]. This module reads the lines and prints
--- the answers; what an entry means is the session's.
---
--- The input is read a line at a time through the event loop and an entry is called from Lua alone, so a program in a
--- page, whose thread the page needs back, may wait here as anywhere in its main function.

local Fs = require("cosmic.fs")
local Repl = require("internal.build.repl")
local Stream = require("cosmic.stream")
local TerminalText = require("internal.build.terminal_text")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where a run reads and writes: what a test stands in for.
  record Io is bare.Io
    --- The lines typed.
    lines: Stream.Lines
  end
  --- Reads entries from `io` until its end and returns the exit code. `prompt` says whether to print one, and `file`
  --- names a file whose text is the first entry.
  talk: function(io: Io, prompt: boolean, file?: string): integer
end

local HELP <const> = "Type Teal: an expression prints its value, a `local` stays for what follows. " ..
  "`:names` lists what you declared, `:quit` ends. Try `Json.encode({ 1, 2 })`.\n"

function verb.talk(io: verb.Io, prompt: boolean, file?: string): integer
  local session, trouble = Repl.new()
  if session == nil then
    io.err("cosmic: repl: " .. trouble)
    return 5
  end
  if file ~= nil then
    local text, why = Fs.read(file)
    if text == nil then
      io.err("cosmic: repl: " .. tostring(why))
      return 5
    end
    local answer = session:enter(text)
    if answer.outcome ~= "ran" then
      local words = if answer.outcome == "more" then "it is not whole" else answer.text end
      io.err("cosmic: repl: " .. file .. ":" .. TerminalText.lines(words))
      return if answer.outcome == "raised" then 5 else 4 end
    end
  end
  local entry = ""
  local said = ""
  while true do
    -- What there is to print goes out in one place, before each read, so a reader that is gone ends the run.
    if prompt then said = said .. (if entry == "" then "> " else "| " end) end
    if said ~= "" then
      local wrote, lost = io.out(said)
      if not wrote then
        io.err("cosmic: repl: " .. bare.lost(lost))
        return 5
      end
      said = ""
    end
    local line, why = io.lines:next()
    if line == nil then
      io.err("cosmic: repl: " .. tostring(why))
      return 5
    end
    if line == false then
      return 0
    end
    local command = if entry == "" then line:match("^%s*:(%a*)%s*$") else nil end
    if command == "quit" or command == "q" then return 0 end
    if command == "names" then
      said = table.concat(session:names(), " ") .. "\n"
    elseif command ~= nil then
      said = HELP
    elseif entry ~= "" and line:find("%S") == nil then
      entry = ""
    else
      local text = entry .. line
      local answer = session:enter(text)
      entry = if answer.outcome == "more" then text .. "\n" else "" end
      if answer.outcome == "ran" then
        if answer.text ~= "" then said = TerminalText.lines(answer.text) .. "\n" end
      elseif answer.outcome ~= "more" then
        io.err(TerminalText.lines(answer.text))
      end
    end
  end
end

verb.spec = {
  name = "repl",
  parsed = function(read: verb_spec.Read): integer
    local file = read.line.words[1]
    local prompt = read.line.set["--prompt"] == true or require("cosmic.proc").tty(Fs.stdin.fd)
    return verb.talk({ out = bare.out, err = bare.err, lines = Stream.lines(Stream.from_fd(Fs.stdin.fd)) }, prompt, file)
  end,
  bare = true,
  exits = "`repl` prints the values its entries gave and exits 0 at the end of its input, 4 when the checker refuses `file`, " ..
    "5 when it cannot read or run it, and 2 on a line it refuses.",
  passthrough = "it reads entries until its input ends",
  guide = "none: `cosmic help repl` says all of it",
  tests = { "cmd.cosmic.repl_test" },
}

return verb
