--- `fork` of the raw process table (core/process.h): the copy runs on from
--- the call, on Linux and macOS. A scoped fork, which is Linux's, is
--- core/fork_scoped_test.tl's; what a copy holds on macOS alone is
--- core/fork_darwin_test.tl's.

local sys = require("cosmic.sys")
local process = require("cosmic.internal.process")
local testing = require("cosmic.internal.testing")
local status_of = require("internal.build.fork_fixture").status_of

--- The child is a copy that runs on from the call: it sees the parent's
--- values, gets 0 from the call, has a pid of its own, and what it writes
--- to a pipe made before the fork the parent reads.
local function test_a_fork_runs_on_in_a_copy()
  local pipe = assert(sys.pipe())
  local before = sys.getpid()
  local carried = "made before the fork"
  local pid, why = process.fork(false)
  if pid == 0 then
    local mine = sys.getpid()
    local said = if mine ~= before then carried else "the child has its parent's pid" end
    local _, _ = sys.write(pipe.writer, said)
    sys.exit(7)
  end
  assert(pid ~= nil, why)
  assert(pid > 0 and pid ~= before, "the parent is answered the child's pid")
  assert(sys.close(pipe.writer))
  assert(status_of(pid) == 7, "the child's own exit status is the one reaped")
  local read = assert(sys.read(pipe.reader, 64))
  assert(sys.close(pipe.reader))
  assert(read == carried, read)
  assert(sys.getpid() == before, "the parent runs on as itself")
end

--- A fork is refused while this process has another thread, which a copy
--- would lack, and made once that thread has ended.
local function test_a_fork_is_refused_while_another_thread_lives()
  local record Forked
    pid: integer?
    why: string?
    number: integer?
  end
  local forked = testing.with_thread(function(): Forked
    local pid, why, number = process.fork(false)
    if pid == 0 then sys.exit(0) end
    return { pid = pid, why = why, number = number }
  end)
  local made = forked.pid
  if made ~= nil then local _ = status_of(made) end
  assert(made == nil, "a fork was made while another thread lived")
  assert(sys.errno_name(forked.number!) == "EBUSY", forked.why)
  -- Joined, the thread may still be counted for a moment, until the
  -- kernel takes it out of the process: a few tries, a millisecond apart.
  local after, after_why, after_number = process.fork(false)
  for _ = 1, 100 do
    if after ~= nil or sys.errno_name(after_number!) ~= "EBUSY" then break end
    local _, _ = sys.nanosleep(1000000)
    after, after_why, after_number = process.fork(false)
  end
  if after == 0 then sys.exit(9) end
  assert(after ~= nil, after_why)
  assert(status_of(after) == 9)
end

--- A fork is refused while a signal guard is open, and made once it is closed.
local function test_a_fork_is_refused_while_a_signal_guard_is_open()
  local guard = assert(process.guard_child_signals())
  local pid, why, number = process.fork(false)
  if pid == 0 then sys.exit(0) end
  assert(process.unguard_child_signals(guard))
  if pid ~= nil then local _ = status_of(pid) end
  assert(pid == nil, "a fork was made while a signal guard was open")
  assert(sys.errno_name(number) == "EBUSY", why)
  local after, after_why = process.fork(false)
  if after == 0 then sys.exit(9) end
  assert(after ~= nil, after_why)
  assert(status_of(after) == 9)
end
