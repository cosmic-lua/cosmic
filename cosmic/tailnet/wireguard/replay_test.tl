--- wireguard-go's replay_test.go (from the Linux kernel's), case for
--- case: counters taken once, the window's edges, counters near and past
--- 2^64 - 2^13 - 1, and the bulk runs forward and back.

local Replay = require("cosmic.tailnet.wireguard.replay")

--- 2^64 - 2^13 - 1, as an unsigned 64-bit integer.
local REJECT <const> = -(1 << 13) - 1
local LIMIT <const> = Replay.WINDOW + 1

--- Checks each counter of `cases` (pairs of a counter and whether it is
--- taken) against one filter, raising at the first that differs.
local function run(filter: Replay.Filter, counters: {integer}, taken: {boolean})
  for i, counter in ipairs(counters) do
    assert(filter:check(counter, REJECT) == taken[i], "case " .. tostring(i))
  end
end

local function test_the_kernel_cases()
  run(Replay.new(), {
    0, 1, 1, 9, 8, 7, 7, LIMIT, LIMIT - 1, LIMIT - 1, LIMIT - 2, 2, 2, LIMIT + 16, 3, LIMIT + 16, LIMIT * 4,
    LIMIT * 4 - (LIMIT - 1), 10, LIMIT * 4 - LIMIT, LIMIT * 4 - (LIMIT + 1), LIMIT * 4 - (LIMIT - 2),
    LIMIT * 4 + 1 - LIMIT, 0, REJECT, REJECT - 1, REJECT, REJECT - 1, REJECT - 2, REJECT + 1, REJECT + 2,
    REJECT - 2, REJECT - 3, 0,
  }, {
    true, true, false, true, true, true, false, true, true, false, true, true, false, true, false, false, true,
    true, false, false, false, true, false, false, false, true, false, false, true, false, false, false, true,
    false,
  })
end

local function test_the_bulk_runs()
  local filter = Replay.new()
  for i = 1, Replay.WINDOW do
    assert(filter:check(i, REJECT))
  end
  assert(filter:check(0, REJECT) and not filter:check(0, REJECT))

  filter = Replay.new()
  for i = 2, Replay.WINDOW + 1 do
    assert(filter:check(i, REJECT))
  end
  assert(filter:check(1, REJECT) and not filter:check(0, REJECT))

  filter = Replay.new()
  for i = Replay.WINDOW + 1, 1, -1 do
    assert(filter:check(i, REJECT))
  end

  filter = Replay.new()
  for i = Replay.WINDOW + 2, 2, -1 do
    assert(filter:check(i, REJECT))
  end
  assert(not filter:check(0, REJECT))

  filter = Replay.new()
  for i = Replay.WINDOW, 1, -1 do
    assert(filter:check(i, REJECT))
  end
  assert(filter:check(Replay.WINDOW + 1, REJECT) and not filter:check(0, REJECT))

  filter = Replay.new()
  for i = Replay.WINDOW, 1, -1 do
    assert(filter:check(i, REJECT))
  end
  assert(filter:check(0, REJECT) and filter:check(Replay.WINDOW + 1, REJECT))
end
