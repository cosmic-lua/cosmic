--- What `spawn`'s `grants` (core/process.h) refuses before any ruleset is
--- made, and what the Landlock ABI query returns where there is none, as
--- core/grants_child_test.tl holds a live child to the ruleset the grants
--- build. A degenerate grant raises at the argument check, and on a
--- kernel with no Landlock the query fails with a reason and an errno, on
--- every platform, so none of it needs a sandbox.

local Test = require("cosmic.test")
local type raw_process = require("internal.cosmic.process")
local Fake = require("cosmic.fake")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")

--- Nothing is read beyond the closure: the fake is built in the
--- test's own directory and never started.
Test.policy{}

local process = require("internal.cosmic.process")

--- A table of up to three fields, each value as untrusted as an untyped
--- caller's (`any`).
local function fields(k1: string, v1: any, k2?: string, v2?: any, k3?: string, v3?: any): {string:any}
  local out: mut {string:any} = {}
  out[k1] = v1
  if k2 ~= nil then out[k2] = v2 end
  if k3 ~= nil then out[k3] = v3 end
  return out
end

--- Starts a program on `options`, as an untyped caller could: whether
--- the start raised, and why.
local function spawn_raised(options: {string:any}): boolean, string
  local started, why = pcall(process.spawn, options as raw_process.SpawnOptions) -- checked: overload_none, cast_refused
  return not started, tostring(why)
end

--- Starts `probe` under a sandbox of the one field `name` holding `value`,
--- and `promises` where given, as an untyped caller could: whether the
--- start raised, and why.
local function raised(probe: string, name: string, value: any, promises?: any): boolean, string
  local argv: {string} = { probe }
  return spawn_raised(fields("path", probe, "argv", argv, "sandbox", fields(name, value, "promises", promises)))
end

local function test_a_degenerate_grant_raises(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  local function raises(grants: any): boolean
    local none: {string} = {}
    local refused, why = raised(probe, "grants", grants, none)
    -- The grant's own refusal, not the one of grants without promises.
    return refused and why:find("promises", 1, true) == nil
  end
  assert(raises({ { path = probe, access = "rq" } }), "a letter that is none")
  assert(raises({ { path = probe, access = "" } }), "no letters")
  assert(raises({ { path = probe, access = "R" } }), "letters are lowercase")
  assert(raises({ { path = "", access = "r" } }), "an empty path")
  assert(raises({ { access = "r" } }), "no path")
  assert(raises({ { path = probe } }), "no access")
  assert(raises({ { path = 1, access = "r" } }), "a path that is no string")
  assert(raises({ probe }), "a grant that is no table")
  assert(raises("r"), "grants that are no list")
  assert(raises({ { path = "a\0b", access = "r" } }), "a path with a NUL")
end

--- Grants without promises raise, on every platform: Landlock holds no
--- bind or listen at an abstract unix name, so a child the ruleset alone
--- held, in the host's network namespace, could serve one a host client
--- reaches (D-Bus, X11). The promises filter is what makes it no socket.
local function test_grants_without_promises_raise(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  local grants: {raw_process.Grant} = { { path = probe, access = "rx" } }
  local refused, why = raised(probe, "grants", grants)
  assert(refused and why:find("grants need promises", 1, true) ~= nil and
      why:find("abstract unix name", 1, true) ~= nil, why)
end

--- A refusal of a malformed option names it, as an error of spawn's
--- argument: the sandbox's promises, rlimits and grants, and the path.
local function test_a_refusal_names_its_field(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  local argv: {string} = { probe }
  local none: {string} = {}
  local function says(path: any, sandbox: {string:any}, want: string)
    local _, text = spawn_raised(fields("path", path, "argv", argv, "sandbox", sandbox))
    assert(text:find("bad argument #1 to 'spawn'", 1, true) ~= nil and text:find(want, 1, true) ~= nil,
      want .. ": " .. text)
  end
  says(probe, fields("promises", { "fly" }), "(sandbox: promises: a promise is ")
  says(probe, fields("rlimits", { nofile = "many" }), "(sandbox: rlimits: an rlimit is an integer)")
  says(probe, fields("rlimits", { stack = 1 }), "(sandbox: rlimits: an rlimit is ")
  says(probe, fields("promises", none, "grants", { { path = 1, access = "r" } }),
    "(sandbox: grants: a grant's path must be a string)")
  says(probe, fields("promises", none, "grants", { { path = probe, access = "q" } }),
    "(sandbox: grants: a grant's access is letters")
  says(7, fields("promises", none), "(path must be a string)")
  says("a\0b", fields("promises", none), "(path contains a NUL byte)")
end

--- A sandbox naming an option spawn no longer has is refused, so a
--- caller that asked for that hold never gets an unconfined child.
local function test_a_sandbox_naming_a_gone_option_raises(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  local none: {string} = {}
  local ruleset_raised, ruleset_why = raised(probe, "ruleset", 0)
  local pledge_raised, pledge_why = raised(probe, "pledge", none)
  for _, said in ipairs({ ruleset_why, pledge_why }) do
    assert(said:find("`grants` and `promises`", 1, true) ~= nil, said)
  end
  assert(ruleset_raised and pledge_raised)
end

local function test_the_landlock_abi_is_a_version_or_a_refusal(_tmp: string)
  local abi, trouble, number = process.landlock_abi()
  if abi == nil then
    assert(type(trouble) == "string" and math.type(number) == "integer", "a failure says why")
    return
  end
  assert(math.type(abi) == "integer" and abi >= 1, "a version: " .. tostring(abi))
end
