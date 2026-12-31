--- Holds [`cmd.cosmic.sh`]: how it reads its line.

local verb = require("cmd.cosmic.sh")

local function test_the_words_after_the_file_are_the_scripts()
  local slot = assert(verb.spec.program_slot)
  assert(slot({ "sh", "-e", "file", "-x" }) == 3)
  assert(slot({ "sh", "-c", "--", "-text", "name" }) == 5)
  assert(slot({ "sh", "-s", "a" }) == 3)
  assert(slot({ "sh", "-ec", "text" }) == nil)
  assert(slot({ "sh", "-i" }) == nil)
  assert(slot({ "sh", "--", "-odd" }) == 3)
end

local function test_with_inferno_too()
  local slot = assert(verb.spec.program_slot)
  assert(slot({ "sh", "--inferno", "-e", "file", "-x" }) == 4)
  assert(slot({ "sh", "--inferno", "-xc", "echo $*", "-a" }) == 5)
  assert(slot({ "sh", "--inferno", "-c", "echo" }) == nil)
  assert(slot({ "sh", "--inferno", "--", "-odd" }) == 4)
end
