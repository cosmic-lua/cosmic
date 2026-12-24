--- `cosmic sh`: the shell of [`internal.shell.session`], from a command line.

local Array = require("cosmic.array")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Verb = require("cmd.cosmic.help.sh")
local bare = require("internal.build.bare")
local type verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The slot of the first word that is the script's and not the shell's: the file, or with `-c` the script's name.
local function program_slot(argv: {string}): integer?
  local slot = 2
  while true do
    local word = argv[slot]
    if word == nil then return nil end
    if word == "--" then return if argv[slot + 1] ~= nil then slot + 1 else nil end end
    if word:sub(1, 1) ~= "-" or word == "-" then return slot end
    -- The text of `-c` follows it.
    if word:find("^%-%a*c$") ~= nil then slot = slot + 1 end
    slot = slot + 1
  end
end

local function run(argv: {string}): integer
  local at = program_slot(argv)
  local words: mut {string} = {}
  for slot = 2, (at or (#argv + 1)) - 1 do
    local word = Array.at(argv, slot)
    -- `-ec` is `-e -c`, as other shells take it.
    local letters = word:match("^%-(%a%a+)$")
    if letters ~= nil and argv[slot - 1] ~= "-c" then
      for letter in letters:gmatch(".") do
        words[#words + 1] = "-" .. letter
      end
    else
      words[#words + 1] = word
    end
  end
  local parsed, trouble = Flags.parse(words, 1, Verb.spec or {})
  if parsed == nil then
    bare.err("cosmic: sh: " .. tostring(trouble))
    return 2
  end
  local args: mut {string} = {}
  if at ~= nil then
    for slot = at, #argv do
      args[#args + 1] = Array.at(argv, slot)
    end
  end
  local text = parsed.values["-c"]
  local name = args[1]
  local options = ""
  for _, letter in ipairs({ "e", "u", "x" }) do
    if parsed.set["-" .. letter] == true then options = options .. letter end
  end
  local typed = text == nil and (name == nil or name == "-")
  if name ~= nil then table.remove(args, 1) end
  return require("internal.shell.session").run({
    text = text, file = if text == nil and not typed then name else nil end, name = if name ~= nil and name ~= "-" then name else "sh" end, args = args,
    interactive = parsed.set["-i"] == true or (typed and Proc.tty(Fs.stdin.fd) and Proc.tty(Fs.stderr.fd)), options = options,
  })
end

verb.spec = {
  name = "sh",
  run = run,
  bare = true,
  program_slot = program_slot,
  exits = "`sh` exits with the status of the last command it ran, 127 where that names no command, and 2 on a line it refuses.",
  passthrough = "its status is that of the commands it runs",
  guide = "none: `cosmic help sh` says all of it",
  tests = { "cmd.cosmic.sh_test" },
}

return verb
