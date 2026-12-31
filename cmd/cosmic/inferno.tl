--- `cosmic inferno`: Inferno's shell, by [`internal.shell.inferno.run`], from a command line.

local Array = require("cosmic.array")
local Page = require("internal.shell.inferno.page")
local Run = require("internal.shell.inferno.run")
local bare = require("internal.build.bare")
local type verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Returns the words after `inferno`.
local function rest(argv: {string}): {string}
  local out: mut {string} = {}
  for slot = 2, #argv do
    out[#out + 1] = Array.at(argv, slot)
  end
  return out
end

--- Returns the slot of the first word that is the script's and not the shell's.
local function program_slot(argv: {string}): integer?
  local line, _ = Run.line(rest(argv))
  local slot = if line ~= nil then line.slot else nil end
  return if slot ~= nil then slot + 1 else nil end
end

local function run(argv: {string}): integer
  local line, trouble = Run.line(rest(argv))
  if line == nil then
    bare.err("cosmic: inferno: " .. trouble)
    return 2
  end
  return Run.run(line)
end

verb.spec = {
  name = "inferno",
  run = run,
  bare = true,
  page = Page.text,
  program_slot = program_slot,
  exits = "`inferno` exits with 0 where the status of the last command is empty, with that status where it is a number, and with 1 for any other.",
  passthrough = "its status is that of the commands it runs",
  guide = "none: doc/guides/inferno.md covers it; the quickstart does not",
  tests = { "cmd.cosmic.inferno_test" },
}

return verb
