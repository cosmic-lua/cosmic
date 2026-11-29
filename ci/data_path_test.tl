local DataPath = require("ci.data_path")
local Fs = require("cosmic.fs")

--- The data is found beside the script that runs, from any working
--- directory, and below the working directory where no script has it.
local function test_data_is_found_beside_the_script(tmp: string)
  local script = tmp .. "/ci/driver.tl"
  assert(Fs.mkdirs(tmp .. "/ci"))
  assert(Fs.write(tmp .. "/ci/x.json", "{}"))
  assert(DataPath.beside(script, "x.json") == tmp .. "/ci/x.json")
  assert(DataPath.beside(script, "y.json") == "ci/y.json")
  assert(DataPath.beside(nil, "x.json") == "ci/x.json")
end
