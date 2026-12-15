--- What the end-to-end tests of [`confine.must_confine`] share (internal/build/must_confine_test.tl and
--- internal/build/must_confine_sandboxed_test.tl): a fake program for a child to start, and a run of one of the children of
--- internal/build/must_confine_children_test.tl in this program. Test support.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")
local test_child = require("internal.build.test_child")
local Test = require("cosmic.test")

local record must_confine_fixture
  --- What a child ended with and printed.
  record Said
    code: integer
    text: string
  end

  --- A fake program built under `tmp` ([`cosmic.fake`]), which a child confined to itself alone can start.
  probe: function(tmp: string): string

  --- Runs the child `name` of internal/build/must_confine_children_test.tl in this program with `args`, in `tmp`, with `set` added
  --- to its environment and COSMIC_SANDBOX otherwise unset, and returns what it ended with and printed.
  run: function(tmp: string, name: string, args: {string}, set?: {string:string}): must_confine_fixture.Said

  --- The same for the child `name` of the test module `module`, which registered it.
  run_in: function(tmp: string, module: string, name: string, args: {string}, set?: {string:string}): must_confine_fixture.Said

  --- What the line `name=` of `said` holds. Raises where the child printed none.
  field: function(said: must_confine_fixture.Said, name: string): string
end

--- A fake built under `tmp` from internal/build/confine_fake.tl, which a confined
--- process starts.
function must_confine_fixture.probe(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake")))
end

function must_confine_fixture.run(tmp: string, name: string, args: {string}, set?: {string:string}): must_confine_fixture.Said
  return must_confine_fixture.run_in(tmp, "internal.build.must_confine_children_test", name, args, set)
end

function must_confine_fixture.run_in(tmp: string, module: string, name: string, args: {string}, set?: {string:string}):
    must_confine_fixture.Said
  local env = Test.environment()
  env["COSMIC_SANDBOX"] = nil
  for key, value in pairs(set or {}) do
    env[key] = value
  end
  local started = Test.cosmic(test_child.words(tmp, module, name, args),
    { env = env, cwd = tmp, stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, text = result.stdout or "" }
end

function must_confine_fixture.field(said: must_confine_fixture.Said, name: string): string
  local value = ("\n" .. said.text):match("\n" .. name .. "=([^\n]*)")
  assert(value ~= nil, name .. " is not among what the child printed: " .. said.text)
  return value
end

return must_confine_fixture
