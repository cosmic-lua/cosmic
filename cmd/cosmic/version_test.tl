--- `cosmic --version`'s command line, run in this process
--- ([`cmd.cosmic.invoke`]): it takes nothing after it. cmd/cosmic/version_tool_test.tl
--- holds what it prints, the digest of this program's own file.

local invoke = require("cmd.cosmic.invoke")
local Test = require("cosmic.test")

-- The worker starts with every module it loads, one grant each, and a start takes 512 at most. The
-- directory of build/ stands for its files, which keeps the count under that as the tree grows.
Test.policy{ grants = { { path = "build", letters = "r" } } }

local function test_version_refuses_a_word_after_it(tmp: string)
  local result = invoke.run({ "--version", "--short" }, { cwd = tmp })
  assert(result.code == 2 and result.stdout == "", result.stdout)
  assert(result.stderr == "cosmic: --version takes nothing after it, not --short\n",
    result.stderr)
end
