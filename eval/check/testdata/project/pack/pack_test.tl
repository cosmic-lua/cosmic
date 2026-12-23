--- [`pack`]: an archive holds what its directory did.
local Fs = require("cosmic.fs")
local pack = require("pack")

local function test_an_archive_lists_its_files(dir: string)
  assert(Fs.mkdirs(dir .. "/src/sub"))
  assert(Fs.write(dir .. "/src/sub/b.txt", "bravo\n"))
  assert(Fs.write(dir .. "/src/a.txt", "alpha"))
  local made, why = pack.create(dir .. "/out.zip", dir .. "/src")
  assert(made, why)
  local lines = pack.lines(assert(pack.files(dir .. "/out.zip")), false)
  assert(table.concat(lines, ",") == "5\ta.txt,6\tsub/b.txt", table.concat(lines, ","))
end
