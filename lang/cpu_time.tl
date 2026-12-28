--- Timing for speed tests whose work runs in C without allocating, where operation counts see nothing: the core's
--- lexer and XML parser scans, a chain of colliding keys, and a SQLite statement. Every other speed test counts its
--- work ([`lang.speed`]), which load does not affect.
---
--- A test compares one piece of work against a multiple of another, never against an absolute time, so a slow machine
--- slows both sides alike. Each side uses its thread's CPU time ([`cosmic.clock`]'s `cpu_ns`), not wall time, so
--- other processes add nothing. Load still slows CPU time through shared caches or sibling hardware threads, and a
--- brief spike can hit only one side. To counter that, each side takes the minimum of several readable samples,
--- alternating between the two sides. The test compares the minimums after each pair of samples and fails only if
--- every pair fails after a few seconds of CPU time (or 3 s of wall time). This waits out a stretch of load that
--- slows one side for more than a dozen pairs instead of mistaking it for real cost.
local Clock = require("cosmic.clock")

local record CpuTime
  --- Returns whether `scaled` costs at most `limit` times `base`, or `false` and the minimum times of the sample
  --- pairs it took. Before failing, it takes at least 12 pairs and continues until they use a few seconds of CPU
  --- time, unless 3 s of wall time pass after the third pair.
  within: function(base: function(), scaled: function(), limit: integer): boolean, string
end

--- Minimum CPU time for a sample, in nanoseconds.
local FLOOR <const> = 5000000
--- Minimum number of sample pairs `within` takes before failing.
local PAIRS <const> = 12
--- Maximum duration for a base-side sample in `within`, in nanoseconds.
local LONGEST <const> = 20000000
--- Total CPU time, in nanoseconds, that `within` spends on sample pairs before failing.
local BUDGET <const> = 5000000000
--- Maximum wall time, in nanoseconds, before `within` stops taking pairs and fails with the times it has. A suite
--- test has 10 s (`suite_test_timeout_s` in internal/ci/orchestration.tl). A test that calls `within` for several
--- forms must stay under that limit, or the harness ends it as a timeout without reporting the ratio. On a loaded
--- runner, a pair takes more wall time than CPU time, so the CPU budget alone does not keep the test under the limit.
local WALL <const> = 3000000000
--- Minimum number of sample pairs `within` takes before passing.
local FEWEST_PAIRS <const> = 3
--- Maximum runs in a sample, for work that takes almost no time.
local MOST_RUNS <const> = 2000

local function elapsed(work: function(), runs: integer): integer
  local started = Clock.cpu_ns()
  for _ = 1, runs do
    work()
  end
  return Clock.cpu_ns() - started
end

--- Returns the CPU time of the first run of `work`, which is cold and not used as a sample.
local function first_run(work: function()): integer
  return math.max(elapsed(work, 1), 1)
end

--- Returns how many runs of `work` make a sample of at least `target`, given that its first run took `first`.
local function runs_for(first: integer, target: integer): integer
  return math.min(MOST_RUNS, target // first + 1)
end

function CpuTime.within(base: function(), scaled: function(), limit: integer): boolean, string
  -- Size each side's sample to about one run of the scaled side, within bounds. That way a stretch of load preempts
  -- both sides equally often, and the scaled side does not inflate the ratio by being a longer target.
  local base_first, scaled_first = first_run(base), first_run(scaled)
  local target = math.min(math.max(FLOOR, scaled_first), LONGEST)
  local base_runs, scaled_runs = runs_for(base_first, target), runs_for(scaled_first, target)
  local small, large = math.maxinteger, math.maxinteger
  -- Alternate samples between the two sides so a stretch of load falls on both. Sampling one side all at once would
  -- put the whole load on it and none on the other. Load only adds time, so each side's minimum falls toward its true
  -- cost. The comparison runs after every pair, and a pass ends the loop, so only a form over the limit at its true
  -- cost takes every pair. A pass waits for a few pairs so one slow base sample alone cannot pass a form.
  local spent = 0
  local pair = 0
  local began = Clock.monotonic_ns()
  while pair < PAIRS or spent < BUDGET do
    if pair >= FEWEST_PAIRS and Clock.monotonic_ns() - began > WALL then
      break
    end
    pair = pair + 1
    local base_total = elapsed(base, base_runs)
    local scaled_total = elapsed(scaled, scaled_runs)
    spent = spent + base_total + scaled_total
    small = math.min(small, base_total // base_runs)
    large = math.min(large, scaled_total // scaled_runs)
    if pair >= FEWEST_PAIRS and large <= limit * small then
      return true, ""
    end
  end
  return false, "took " .. tostring(large // 1000) .. " us against " .. tostring(small // 1000) .. " us, over " .. tostring(limit) ..
    " times (" .. tostring(pair) .. " pairs, " .. tostring((Clock.monotonic_ns() - began) // 1000000) .. " ms of wall time)"
end

return CpuTime
