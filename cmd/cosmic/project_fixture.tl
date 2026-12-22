--- The `cosmic` a test runs in a project of its own, in this process. Test support.

local Env = require("cosmic.env")
local invoke = require("cmd.cosmic.invoke")

local record project_fixture
end

--- `cosmic <args>` in `dir`, built without the shared cache, which lives outside the test's own directory.
function project_fixture.cosmic(dir: string, args: {string}): invoke.Result
  return invoke.run(args, { cwd = dir,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) } })
end

return project_fixture
