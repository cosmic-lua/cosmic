--- A child of a module that declares `lua` ([`cosmic.test`]) runs a sealed database of the module's closure and of
--- what `cosmic -e` loads (internal/build/test_inputs.tl's `lua_loads`), and the core asks cosmic.errors for an
--- uncaught error's guidance (core/main.c's `ask_guidance`): this module requires nothing that holds cosmic.errors,
--- so only `lua_loads` puts it where the child finds it. Without it the child prints no guidance, silently.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

--- An uncaught error in a child is followed by the core's `cosmic: hint:` line ([`Errors.guidance`]).
local function test_an_uncaught_error_in_a_child_is_guided()
  local started = Test.cosmic({ "-e", "error(\"attempt to call a nil value (method 'spin')\")" },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  local said = ran.stderr or ""
  assert(not ran.ok, said)
  assert(said:find("\ncosmic: hint: 'spin' is nil on that value", 1, true) ~= nil, said)
end
