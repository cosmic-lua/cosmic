--- Shared fixtures for the core's allocation-failure and descriptor tests (core/allocation_*_test.tl and
--- core/socket_test.tl). Provides a runner that refuses each allocation in turn, a helper that returns the
--- descriptor the next open will get, and a check for C heap leaks. Test support.

local plural = require("lang.plural")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

local record allocation_fixture
end

--- Runs `work` once per allocation it makes, refusing that allocation, and a final time with no refusal. Returns the
--- number of runs ended by a refusal. A run with no refusal must succeed.
---
--- The first run is one more with no refusal. Lua reads a function at its first call, and what it read under a refusal
--- stays read, so the runs after it would make fewer allocations and pass over some. What a cleanup does where the
--- functions it calls are unread is thus not tested here. `work` is called again after it succeeded: where it uses
--- something up, `settle` makes another.
---
--- When given, `settle` runs after each run with allocations enabled again, to release resources the run acquired.
--- `work` cannot release them itself because a worker's coverage hook runs Lua between any two lines and can itself
--- be refused. A refusal can therefore fall between a binding's return and the line that would release what it
--- returned.
function allocation_fixture.under_every_failure(work: function(), settle?: function()): integer
  local ended = 0
  work()
  if settle ~= nil then settle() end
  collectgarbage("collect")
  for after = 0, 1000000 do
    testing.fail_allocations(after)
    local ok, failure = pcall(work)
    local refused = testing.allow_allocations()
    if settle ~= nil then settle() end
    collectgarbage("collect")
    if refused == 0 then
      assert(ok, "the work failed with every allocation granted: " .. tostring(failure))
      return ended
    end
    ended = ended + 1
  end
  error("the work never ran with every allocation granted")
end

--- Returns the descriptor number handed to the next open (the lowest free descriptor, so an earlier descriptor left
--- open produces a higher number). `tmp` is the directory where the probe file is opened.
function allocation_fixture.next_descriptor(tmp: string): integer
  local fd = assert(sys.open(tmp .. "/probe", sys.O_CREAT | sys.O_RDWR, 420))
  local _, _ = sys.close(fd)
  return fd
end

--- Asserts the core's own C heap holds what it held when `c_heap`
--- returned `before_bytes` and `before_blocks`: a block a refusal path
--- forgot to free shows here.
function allocation_fixture.assert_c_heap(before_bytes: integer, before_blocks: integer, what: string)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  assert(bytes == before_bytes and blocks == before_blocks,
    what .. " left " .. plural.count(blocks - before_blocks, "block") .. " (" ..
      plural.count(bytes - before_bytes, "byte") .. ") on the C heap")
end

return allocation_fixture
