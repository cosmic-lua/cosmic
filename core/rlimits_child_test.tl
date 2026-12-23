--- `spawn`'s `rlimits` (core/process.h) on a live child: the limits the
--- child reads back with getrlimit, soft and hard together. The child is a
--- fake built from internal/build/rlimits_child_fake.tl, which prints the limits
--- its args name. A host
--- that refuses to set one (ENOSYS: anything but Linux) skips the test
--- (Test.skip).

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.rlimits_child_fake")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")

Test.policy{}

local process = require("internal.cosmic.process")

--- What the case `args` printed in a fake started with `rlimits`, or nil and why
--- the start was refused.
local function run(tmp: string, rlimits: {string:integer}, args: {string}): (string) | (nil, string, integer)
  local program = assert(Fake.build(tmp .. "/fake", "internal.build.rlimits_child_fake"))
  local path = tmp .. "/said"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid, trouble, errno = process.spawn({ path = program, argv = { program, table.unpack(args) }, stdout = output,
    stderr = output, sandbox = { rlimits = rlimits } })
  if pid == nil then
    local _, _ = sys.close(output)
    return nil, trouble, errno
  end
  local status = assert(process.waitpid(pid, false))
  local _, _ = sys.close(output)
  assert(status.code == 0, "the fake ended " .. tostring(status.code) .. ": " .. tostring((assert(Fs.read(path)))))
  return (assert(Fs.read(path)))
end

local function test_every_limit_is_the_childs_soft_and_hard(tmp: string)
  local said, why, errno = run(tmp, { nofile = 48, fsize = 1 << 30, cpu = 5, core = 0 },
    { "rlimit", "nofile", "fsize", "cpu", "core" })
  if said == nil then
    assert(errno == sys.ENOSYS, why)
    if assert(sys.uname()).sysname == "Linux" then Test.skip(why) end
    return
  end
  assert(said == "nofile 48 48\nfsize 1073741824 1073741824\ncpu 5 5\ncore 0 0\n", said)
end

local function test_a_limit_not_named_is_the_one_the_child_inherits(tmp: string)
  local said, why, errno = run(tmp, { core = 0 }, { "rlimit", "core", "cpu" })
  if said == nil then
    assert(errno == sys.ENOSYS, why)
    if assert(sys.uname()).sysname == "Linux" then Test.skip(why) end
    return
  end
  local own = assert(sys.getrlimit(sys.RLIMIT_CPU))
  assert(said == ("core 0 0\ncpu %d %d\n"):format(own.soft, own.hard), said)
end

local function test_math_maxinteger_is_no_limit_and_an_empty_table_names_none(tmp: string)
  local said, why, errno = run(tmp, { fsize = math.maxinteger }, { "rlimit", "fsize" })
  if said == nil then
    assert(errno == sys.ENOSYS, why)
    if assert(sys.uname()).sysname == "Linux" then Test.skip(why) end
    return
  end
  assert(said == ("fsize %d %d\n"):format(math.maxinteger, math.maxinteger), said)
  local none = assert(run(tmp, {}, { "rlimit", "core" }))
  local own = assert(sys.getrlimit(sys.RLIMIT_CORE))
  assert(none == ("core %d %d\n"):format(own.soft, own.hard), none)
end

local function test_a_limit_the_call_cannot_hold_raises(tmp: string)
  local program = assert(Fake.build(tmp .. "/fake", "internal.build.rlimits_child_fake"))
  local function refuses(sandbox: any, text: string)
    -- `pcall` in a chunk loaded as text, which no checker reads: the checker refuses a malformed `sandbox` where it reads the call.
    local call = assert(load("return pcall(...)"))
    local ok, why = call(process.spawn, { path = program, argv = { program, "print", "x" }, sandbox = sandbox })
    assert(ok == false and tostring(why):find(text, 1, true) ~= nil, text .. ": " .. tostring(why))
  end
  refuses({ rlimits = { bogus = 1 } }, "an rlimit is")
  refuses({ rlimits = { nofile = "many" } }, "an rlimit is an integer")
  refuses({ rlimits = { nofile = 1.5 } }, "an rlimit is an integer")
  refuses({ rlimits = { fsize = -1 } }, "an rlimit is not negative")
  refuses({ rlimits = "nofile" }, "rlimits must be a table")
  refuses({ rlimits = { [1] = 4 } }, "an rlimit is")
end
