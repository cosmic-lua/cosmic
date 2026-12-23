--- A child of a module that declares `lua` ([`cosmic.test`]) runs a sealed database of the module's closure and of
--- what `cosmic -e` loads (internal/build/test_inputs.tl's `lua_loads`), and the core asks cosmic.errors for an
--- uncaught error's place and guidance (core/main.c's `ask_errors`): this module requires nothing that holds cosmic.errors,
--- so only `lua_loads` puts it where the child finds it. Without it the child prints no guidance, silently.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

-- The guidance is read from the catalog, which a store without its texts leaves out.
Test.policy{ profiles = { "cosmic" }, store_text = true }

--- An uncaught error in a child is followed by the core's lines of guidance ([`Errors.guidance`]).
local function test_an_uncaught_error_in_a_child_is_guided()
  local started = Test.cosmic({ "-e", "error(\"spin: No such file or directory\", 0)" },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  local said = ran.stderr or ""
  assert(not ran.ok, said)
  assert(said:find("Errno.ENOENT", 1, true) ~= nil, said)
end

--- What `!` and `assert` raise says no place, so the core names the line of the program, not the library's, that raised
--- ([`Errors.position`]). A message that names its own line is told it once.
local function test_an_uncaught_error_names_the_programs_line(tmp: string)
  local file = tmp .. "/file.tl"
  local function said(source: string): string
    assert(Fs.write(file, source))
    local started = Test.cosmic({ "--standalone", file }, { stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(60) })
    local ran = assert(Child.run(started.argv, started.options))
    assert(ran.code == 1, tostring(ran.stderr))
    return ran.stderr or ""
  end
  local bang = said('local Fs = require("cosmic.fs")\n  Fs.read("/nope")!\n')
  assert(bang:find("cosmic: /nope: No such file or directory\ncosmic: at " .. file .. ':2: Fs.read("/nope")!\n', 1, true) ~=
      nil, bang)
  local asserted = said('local Fs = require("cosmic.fs")\nassert(Fs.read("/nope"))\n')
  assert(asserted:find("cosmic: at " .. file .. ':2: assert(Fs.read("/nope"))\n', 1, true) ~= nil, asserted)
  local caught = said('local Test = require("cosmic.test")\nTest.raises(function() end)\n')
  assert(caught:find("cosmic: at " .. file .. ":2: Test.raises(function() end)\n", 1, true) ~= nil, caught)
  local tailed = said('local Test = require("cosmic.test")\nreturn function(_argv: {string}): string\n' ..
      '  return Test.raises(function() end)\nend\n')
  assert(tailed:find("cosmic: at internal/build", 1, true) == nil, "the tool's frames are not the program's: " .. tailed)
  local blamed = said('local function f() error("two", 2) end\nf()\n')
  assert(blamed:find("cosmic: at " .. file .. ":2: f()\n", 1, true) ~= nil, blamed)
end
