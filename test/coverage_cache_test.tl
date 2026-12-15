local Compiled = require("cosmic.internal.compiled")
local Globals = require("cosmic.internal.globals")
local Hits = require("internal.build.coverage_hits")

--- The hits `snapshot` holds for the chunk `name`.
local function hits_of(snapshot: {string: {integer: boolean}}, name: string): {integer: boolean}
  local found = snapshot[name]
  assert(found, name .. " has hits in the snapshot")
  return found
end

local function test_distinct_long_strings_with_same_source_merge_hits()
  local name = "coverage.same." .. string.rep("long", 40)
  local first = assert(Compiled.load("local n = 1\nreturn n", "@" .. name, {}))
  assert(first() == 1)
  local before = Hits.snapshot()
  local second = assert(Compiled.load(string.rep("\n", 8192) .. "local n = 2\nreturn n", "@" .. name, {}))
  assert(second() == 2)
  local after = Hits.snapshot()
  assert(hits_of(after, name)[1] == true)
  assert(hits_of(after, name)[8193] == true, "equal source names must union their hits")
  assert(hits_of(before, name)[8193] == nil, "snapshots must not acquire later hits")
  hits_of(after, name)[1] = nil -- checked: view_written
  after[name] = {} -- checked: view_written
  assert(hits_of(Hits.snapshot(), name)[1] == true, "snapshot mutation must not change collection")
end

local function test_source_identity_survives_collection_and_stack_reuse()
  for i = 1, 40 do
    local name = "coverage.retained." .. tostring(i) .. string.rep("long", 40)
    local probe = assert(Compiled.load("return 42", "@" .. name, {}))
    assert(probe() == 42)
    -- Previous closures are unreachable; only their source names stay rooted.
    -- Long source strings are not interned; cached pointers must stay rooted.
    collectgarbage("collect")
  end
  collectgarbage("collect")
  local hits = Hits.snapshot()
  for i = 1, 40 do
    local name = "coverage.retained." .. tostring(i) .. string.rep("long", 40)
    assert(hits_of(hits, name)[1] == true, "collected chunks must retain their source identity")
  end
end

local coroutine_probe = assert(Compiled.load(table.concat({
  "while true do",
  "  coroutine.yield(42)",
  "end",
}, "\n"), "@coverage.coroutine.sessions", Globals.table()))
local shared_thread = coroutine.create(coroutine_probe) -- checked: overload_none

local function check_fresh_session_and_coroutine()
  local before = Hits.snapshot()
  assert(before["coverage.coroutine.sessions"] == nil, "a session must start with no previous hits")
  local ok, value = coroutine.resume(shared_thread)
  assert(ok and value == 42, "a coroutine must survive collector session changes")
  local after = Hits.snapshot()
  assert(hits_of(after, "coverage.coroutine.sessions")[2] == true)
end

local function test_first_coroutine_session()
  check_fresh_session_and_coroutine()
end

local function test_second_coroutine_session()
  check_fresh_session_and_coroutine()
end

local function test_coverage_does_not_retain_captured_values()
  local probe = assert(load(table.concat({
    "local weak = setmetatable({}, {__mode = 'v'})",
    "do",
    "  local payload = {}",
    "  weak[1] = payload",
    "  local env = {payload = payload}",
    "  local closure = assert(load('return payload', '@coverage.capture.' .. string.rep('long', 40), 't', env))",
    "  assert(closure() == payload)",
    "end",
    "collectgarbage('collect')",
    "collectgarbage('collect')",
    "assert(weak[1] == nil, 'coverage must not retain a closure environment')",
  }, "\n"), "@coverage.capture.check", "t", Globals.table()))
  probe()
end
