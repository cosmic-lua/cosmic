--- Proves that the environment has no parser of [`cosmic.xml`] trace what it reads to stderr, as expat's own debug
--- variables would.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")

-- The snippet requires it.
local type _ = require("cosmic.xml")

Test.policy{ profiles = { "cosmic" } }

local function test_expats_debug_variables_are_not_read()
  local relaunch = Test.relaunch()
  local env: mut {string: string} = {}
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  for _, name in ipairs({ "EXPAT_ENTROPY_DEBUG", "EXPAT_ACCOUNTING_DEBUG", "EXPAT_ENTITY_DEBUG", "EXPAT_MALLOC_DEBUG" }) do
    env[name] = "3"
  end
  local argv: mut {string} = { table.unpack(relaunch.argv) }
  argv[#argv + 1] = "-e"
  argv[#argv + 1] = "local Xml = require(\"cosmic.xml\") local p <close> = Xml.parser()! " ..
    "assert(#p:feed(\"<!DOCTYPE a [<!ENTITY e 'x'>]><a>&e;</a>\")! > 0) p:finish()! print(\"read\")"
  local said = assert(Child.run(argv, { env = env, fds = relaunch.fds, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) }))
  assert(said.ok and said.stdout == "read\n" and said.stderr == "", tostring(said.stdout) .. tostring(said.stderr))
end
