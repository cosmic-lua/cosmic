--- The case of cmd/cosmic/version_test.tl that reads the store beyond this
--- module's closure: `cosmic help` describes `cosmic --version` from
--- the docs (cmd/cosmic/version_tool_test.tl reads the program's file).

local Test = require("cosmic.test")
local invoke = require("cmd.cosmic.invoke")

--- `store`: `help version`, run in this process, reads every module's
--- docs through [`Store.databases()`].
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function test_help_describes_version_by_either_spelling(tmp: string)
  for _, word in ipairs({ "version", "--version" }) do
    local result = invoke.run({ "help", word }, { cwd = tmp })
    assert(result.code == 0, result.stderr)
    assert(result.stdout:find("`cosmic --version`: prints `cosmic <hex> <name>`", 1, true),
      result.stdout)
  end
end
