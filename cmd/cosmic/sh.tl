--- `cosmic sh`: the shell of [`internal.shell.session`], from a command line.

local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Line = require("internal.shell.line")
local Proc = require("cosmic.proc")
local bare = require("internal.build.bare")
local type verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Returns the words after `sh`.
local function rest(argv: {string}): {string}
  local out: mut {string} = {}
  for slot = 2, #argv do
    out[#out + 1] = Array.at(argv, slot)
  end
  return out
end

--- Returns the slot of the first word belonging to the script rather than the shell: the file, or with `-c` the
--- script's name.
local function program_slot(argv: {string}): integer?
  local line, _ = Line.read(rest(argv))
  local slot = if line ~= nil then line.slot else nil end
  return if slot ~= nil then slot + 1 else nil end
end

local function run(argv: {string}): integer
  local line, trouble = Line.read(rest(argv))
  if line == nil then
    bare.err("cosmic: sh: " .. trouble)
    return 2
  end
  local typed = line.text == nil and line.file == nil
  return require("internal.shell.session").run({
    text = line.text, file = line.file, name = line.name, args = line.args, options = line.options,
    interactive = line.interactive or (typed and Proc.tty(Fs.stdin.fd) and Proc.tty(Fs.stderr.fd)),
  })
end

verb.spec = {
  name = "sh",
  run = run,
  bare = true,
  program_slot = program_slot,
  exits = "`sh` exits with the status of the last command it ran, 127 where that names no command, and 2 on a line it refuses.",
  passthrough = "its status is that of the commands it runs",
  guide = "none: doc/guides/shell.md covers it; the quickstart does not",
  tests = { "cmd.cosmic.sh_test" },
}

return verb
