--- Holds [`cmd.cosmic.inferno`]: how it reads its line.

local verb = require("cmd.cosmic.inferno")

local function test_the_words_after_the_file_are_the_scripts()
  local slot = assert(verb.spec.program_slot)
  assert(slot({ "inferno", "-e", "file", "-x" }) == 3)
  assert(slot({ "inferno", "-xc", "echo $*", "-a" }) == 4)
  assert(slot({ "inferno", "-c", "echo" }) == nil)
  assert(slot({ "inferno", "--", "-odd" }) == 3)
end
