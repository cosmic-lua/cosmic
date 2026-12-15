--- SIGPIPE as a spawned program starts with it, on every system: a
--- module of its own, because this process ignores SIGPIPE for good once
--- anything of it does, and the case must first learn whether it was
--- started so. core/syscalls_test.tl reads the same from Linux's
--- /proc/self/status, which macOS has none of.

local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_sigpipe_fake")

local process = require("cosmic.internal.process")

--- How a fake program ([`cosmic.fake`]) ends writing to a pipe no
--- one reads, handed as its descriptor 3: the signal that ended it, or
--- 0 where its write failed instead (EPIPE), as one that ignores
--- SIGPIPE's does.
local function writing_to_a_closed_pipe(probe: string): integer
  local ends = assert(sys.pipe())
  local _, _ = sys.close(ends.reader)
  local pid = assert(process.spawn({ path = probe, argv = { probe, "write-fd", "3", "lost" },
    fds = { [3] = ends.writer } }))
  local _, _ = sys.close(ends.writer)
  local status = assert(process.waitpid(pid, false))
  if status.signal > 0 then return status.signal end
  assert(status.code == 1, tostring(status.code))
  return 0
end

--- Ignoring SIGPIPE for this process leaves a spawned program's inherited
--- disposition intact: default when this process installed the ignore,
--- ignored when it was already ignored at this process's start.
local function test_a_child_keeps_the_inherited_sigpipe_disposition(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_sigpipe_fake"))
  local inherited = writing_to_a_closed_pipe(probe)
  assert(inherited == 0 or inherited == sys.SIGPIPE, "ended by " .. tostring(inherited))
  assert(process.ignore_sigpipe())
  local ended = writing_to_a_closed_pipe(probe)
  assert(ended == inherited, "ended by " .. tostring(ended) .. ", inherited " .. tostring(inherited))
end
