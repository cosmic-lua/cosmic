--- [`mirror`]: a source keeps to its own files.
local Fs = require("cosmic.fs")
local mirror = require("mirror")

local function test_a_folder_reads_its_files_and_nothing_above(dir: string)
  assert(Fs.mkdirs(dir .. "/site"))
  assert(Fs.write(dir .. "/site/a.txt", "alpha\n"))
  assert(Fs.write(dir .. "/secret.txt", "secret\n"))
  local source = assert(mirror.open(dir .. "/site"))
  assert(source:read("a.txt") == "alpha\n")
  assert(source:read("../secret.txt") == nil)
end
