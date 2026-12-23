--- What the tests of `cosmic sandbox` share (cmd/cosmic/sandbox_tool_test.tl,
--- sandbox_refusal_tool_test.tl, sandbox_seal_tool_test.tl and
--- sandbox_closure_tool_test.tl): a run of the verb as this program from a
--- directory, and what a run left of the directories it seals into. Test
--- support. The tests of other verbs, which feed standard input and need
--- 30 s, have [`internal.build.tool_fixture`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local searchable = require("internal.build.searchable")

local record sandbox_tool_fixture
  --- How a run of the program ended and what it printed.
  record Ran
    code: integer
    out: string
    err: string
  end
end

--- Runs `cosmic <words>` in `dir` with the descriptors `fds` handed on,
--- and returns how it ended. A root caller's program runs as a user of its
--- own, who must be able to search `dir`: a caller makes it searchable
--- first ([`internal.build.searchable`]).
--- @param dir the directory it starts in
--- @param words its command line after the program
--- @param fds descriptors of this process to hand on, by their number there
function sandbox_tool_fixture.cosmic(dir: string, words: {string}, fds?: {integer:integer}): sandbox_tool_fixture.Ran
  local started = Test.cosmic(words, {
    cwd = dir, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), fds = fds,
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

--- Runs `cosmic <words>` in `dir`, made searchable first, under this test's environment ([`Test.environment`]),
--- within 120 s: a run that seals a database beneath TMPDIR, which a root caller's child runs as a user of its own
--- must reach.
--- @param dir the directory it starts in
--- @param words its command line after the program
--- @param tmpdir the TMPDIR it seals beneath, in place of the test's
function sandbox_tool_fixture.sealing(dir: string, words: {string}, tmpdir?: string): sandbox_tool_fixture.Ran
  searchable.open(dir)
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    env[name] = value
  end
  if tmpdir ~= nil then env["TMPDIR"] = tmpdir end
  local started = Test.cosmic(words, {
    cwd = dir, env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(120),
  })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "" }
end

--- What runs of [`sandbox_tool_fixture.sealing`] left of the directories they seal into (`sandbox-*`), under the
--- TMPDIR they are given ([`Test.environment`]'s): inside a runner the test's own directory, not this process's
--- TMPDIR.
function sandbox_tool_fixture.left_over(): {string}
  local found: mut {string} = {}
  local given = assert(Test.environment()["TMPDIR"], "a run is given a TMPDIR")
  for _, name in ipairs((assert(Fs.list(given)))) do
    if name:find("^sandbox%-") then found[#found + 1] = name end
  end
  return found
end

return sandbox_tool_fixture
