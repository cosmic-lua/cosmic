--- What `spawn`'s `promises` (core/process.h) refuses before anything
--- starts, as core/promises_child_test.tl holds a live child to the filter
--- they make: a promise no one keeps, and `nest` on a start that has no
--- root and pid namespace of its own to hold what it lets through. The
--- refusal is the argument check's, on every platform, and starts no
--- child, so it needs no sandbox.

local Test = require("cosmic.test")
local root_fixture = require("internal.build.root_fixture")
local type raw_process = require("internal.cosmic.process")
local Fake = require("cosmic.fake")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")

--- Nothing is read beyond the closure: the fake is built in the
--- test's own directory and never started.
Test.policy{}

local process = require("internal.cosmic.process")

local function test_a_promise_no_one_keeps_is_refused_before_a_start(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  for _, bad in ipairs({ "inet", "" }) do
    local started = pcall(process.spawn, { path = probe, argv = { probe }, -- checked: overload_none
      sandbox = { promises = { bad } } })
    assert(not started, bad .. " is no promise")
  end
  local numeric: any = { 1 } -- checked: any_use
  assert(not pcall(process.spawn, { path = probe, argv = { probe }, -- checked: overload_none
    sandbox = { promises = numeric as {string} } })) -- checked: cast_refused
  local scalar: any = "fork" -- checked: any_use
  assert(not pcall(process.spawn, { path = probe, argv = { probe }, -- checked: overload_none
    sandbox = { promises = scalar as {string} } })) -- checked: cast_refused
end

local function test_nest_is_a_promise_of_a_root_and_pid_namespace_of_its_own(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  -- It lets signals reach any pid and files rest on mounts, which only a
  -- policy's root and pid namespace hold: no start without them keeps it.
  for _, sandbox in ipairs({ {}, { offline = true }, { unveil = root_fixture.of { reads = { probe } } } }) do -- checked: literal_needs_type
    local sandboxed = sandbox as raw_process.Sandbox -- cast: each shape is a partial sandbox -- checked: cast_refused
    sandboxed.promises = { "nest" }
    local started, why = pcall(process.spawn, { path = probe, argv = { probe }, -- checked: overload_none
      sandbox = sandboxed })
    assert(not started and tostring(why):find("nest", 1, true) ~= nil, tostring(why))
  end
end
