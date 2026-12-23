--- What `cosmic test --bench --against` refuses before it starts a side.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local logger = require("internal.build.logger")
local test_against = require("internal.build.test_against")
local tree = require("internal.build.tree")

--- The exit code `ask` runs to, and what the logger is given to complain of meanwhile, a line each.
local function refused(ask: test_against.Ask): integer, string
  local said: mut {string} = {}
  local log = logger.log
  local complain = log.complain
  log.complain = function(_: Log.Logger, line: string): Failure?
    said[#said + 1] = line
    return nil
  end
  local code = 0
  local ran, err = pcall(function() code = test_against.run(ask) end)
  log.complain = complain
  assert(ran, tostring(err))
  return code, table.concat(said, "\n")
end

-- In cosmic's own tree a copy of a tree test file outside the checkout is checked as a project's file, which the
-- tree's markers do not excuse: a binary is refused, and the refusal names a commit or a checkout instead.
local function test_a_binary_is_refused_in_cosmic_s_own_tree(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/core"))
  local binary = tmp .. "/old-cosmic"
  assert(Fs.write(binary, "#!/bin/sh\nexit 0\n", 0x1ed))
  local code, said = refused({ root = root, selectors = {}, old = binary, target_ms = 1, target_given = false,
    json = false, built = (assert(tree.built_from(root))) })
  assert(code == 2, said)
  assert(said:find("/old-cosmic is a binary, and in cosmic's own tree", 1, true) ~= nil, said)
  assert(said:find("name a commit (--against main) or a checkout of cosmic", 1, true) ~= nil, said)
end
