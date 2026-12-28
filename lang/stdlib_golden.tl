--- Writes the golden file for the standard library's declarations, [`testdata/stdlib/globals.txt`]. It lists every
--- global and library member that the checker lowers [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`] to, along with
--- its type ([`Programs.dump`]). [`lang/stdlib_test.tl`] checks the declarations against this file. Run
--- `bin/cosmic lang/stdlib_golden.tl` from the tree's root after editing either declaration file and inspect the diff
--- for widened types or removed members.
local Fs = require("cosmic.fs")
local Programs = require("lang.check_programs")

local function main()
  local prelude = assert(Fs.read("lang/prelude.d.tl"))
  local stdlib = assert(Fs.read("lang/stdlib.d.tl"))
  assert(Fs.mkdirs("testdata/stdlib"))
  assert(Fs.write("testdata/stdlib/globals.txt", Programs.dump(prelude, stdlib)))
  print("written to testdata/stdlib/globals.txt")
end

main()
