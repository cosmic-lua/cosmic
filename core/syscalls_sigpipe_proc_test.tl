--- The SIGPIPE inheritance contract, as Linux's /proc reports it.

local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_sigpipe_proc_fake")
local process = require("internal.cosmic.process")

local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/probe", "internal.build.syscalls_sigpipe_proc_fake")))
end

Test.policy{ profiles = { "proc" }, requires = { "proc" } }

--- Linux exposes the inherited SIGPIPE disposition and the ignore this
--- process installs in /proc. A spawned child keeps only the inherited one.
local function test_a_child_keeps_the_inherited_sigpipe_mask(tmp: string)
  local probe = probe_in(tmp)
  local function ignored(text: string): integer
    return math.tointeger(tonumber(assert(text:match("SigIgn:%s*(%x+)"), text), 16)) as integer -- checked: cast_refused
  end
  local status = sys.open("/proc/self/status", sys.O_RDONLY)
  assert(status)
  local own = assert(sys.read(status, 65536))
  local _, _ = sys.close(status)
  local bit = 1 << (sys.SIGPIPE - 1)
  local inherited = ignored(own) & bit
  assert(process.ignore_sigpipe())
  local current = assert(sys.open("/proc/self/status", sys.O_RDONLY))
  assert((ignored((assert(sys.read(current, 65536)))) & bit) ~= 0)
  assert(sys.close(current))
  local output = assert(sys.open(tmp .. "/status", sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC, 384))
  local pid = assert(process.spawn({ path = probe, argv = { probe, "cat", "/proc/self/status" },
    stdout = output }))
  assert(assert(process.waitpid(pid, false)).code == 0)
  local child = assert(sys.pread(output, 65536, 0))
  local _, _ = sys.close(output)
  assert((ignored(child) & bit) == inherited, child)
end
