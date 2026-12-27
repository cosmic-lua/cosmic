local DataPath = require("internal.ci.data_path")
local Fs = require("cosmic.fs")

--- The data is found in the project of the script that runs, from any working
--- directory, and below the working directory where no script has it.
local function test_data_is_found_beside_the_script(tmp: string)
  local script = tmp .. "/cmd/ci/main.tl"
  assert(Fs.mkdirs(tmp .. "/internal/ci"))
  assert(Fs.write(tmp .. "/internal/ci/x.json", "{}"))
  assert(DataPath.beside(script, "x.json") == tmp .. "/internal/ci/x.json")
  assert(DataPath.beside(script, "y.json") == "internal/ci/y.json")
  assert(DataPath.beside(nil, "x.json") == "internal/ci/x.json")
end
