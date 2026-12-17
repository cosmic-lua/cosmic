--- A result a C function built in a boxed buffer steps no stopped collector, empty or not
--- (patch/lua/40-pushresult-empty-no-gc-step.txt). [`Fs.read`] ends with a 64 KiB read at end of file, so it builds an
--- empty boxed result every call; the stock luaL_pushresult forced one basic step on each, even while the collector was
--- stopped. A result that is not empty charges its length, and steps only a running collector.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{}

local function empty_read(): boolean
  local text = Fs.read("/dev/null")
  return text == ""
end

local function collector(stop: boolean)
  if stop then collectgarbage("stop") else collectgarbage("restart") end
end

--- Stops the collector, drops the only strong reference to a table a weak table holds, runs `calls` calls of `call`, and
--- says whether the table is still held: a collection step in between would have freed it.
local survives = assert(load([[
  local call, calls, collector = ...
  local weak = setmetatable({}, { __mode = "v" })
  collector(true)
  weak[1] = {}
  for _ = 1, calls do assert(call()) end
  local held = weak[1] ~= nil
  collector(false)
  return held
]], "=empty_result_gc", "t"))

local function test_empty_reads_run_no_collection_step()
  local held = survives(empty_read, 200, collector)
  assert(held is boolean, "the chunk returned no answer")
  assert(held, "200 empty reads with the collector stopped collected a dropped table")
end

local function boxed_rep(): boolean
  return #string.rep("x", 100000) == 100000
end

local function test_boxed_results_step_no_stopped_collector()
  local held = survives(boxed_rep, 200, collector)
  assert(held is boolean, "the chunk returned no answer")
  assert(held, "200 boxed 100 KB results with the collector stopped collected a dropped table")
end

local function test_the_probe_sees_a_collection()
  -- The check above means something only if 200 forced steps, as many as the stock luaL_pushresult ran there, free the
  -- table.
  local held = survives(function(): boolean collectgarbage("step") return true end, 200, collector)
  assert(held is boolean, "the chunk returned no answer")
  assert(not held, "200 forced collection steps left the dropped table held")
end
