local Fixture = require("internal.ci.fixture")
local Process = require("internal.ci.process")
local Test = require("cosmic.test")

Test.policy{ profiles = { "system" } }

local function test_await_ready_reads_the_childs_readiness(tmp: string)
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  local ready = Process.fifo(tmp, diagnostics, "ready")
  Process.supervised(function(active: Process.Fleet)
    local child = Process.start("paused", { "/bin/sh", "-c",
      "printf 'ready\\n' > \"$1\"", "sh", ready }, tmp,
      Fixture.environment(), diagnostics)
    Process.adopt(active, child)
    Process.await_ready(tmp, diagnostics, "paused", ready, child)
    assert(Process.finish(child).ok)
  end)
end

-- A child that exits without writing its readiness fails the wait
-- then, naming the exit, rather than once the bound has passed.
local function test_await_ready_fails_when_the_child_exits_first(tmp: string)
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  local ready = Process.fifo(tmp, diagnostics, "ready")
  local called, failure = pcall(function(): boolean
    Process.supervised(function(active: Process.Fleet)
      local child = Process.start("early", { "/bin/sh", "-c", "exit 7" }, tmp,
        Fixture.environment(), diagnostics)
      Process.adopt(active, child)
      Process.await_ready(tmp, diagnostics, "early", ready, child)
    end)
    return true
  end)
  local why = tostring(failure)
  assert(not called and why:find("early exited before it was ready (code=7", 1, true) ~= nil,
    why)
end

-- A child still running at the bound of its finish is sampled beside its streams, then ended, timed out. The shell
-- execs its sleep: a child is started in no group of its own, so ending a shell that forked one left the sleep
-- running past the test, whose worker then retired.
local function test_a_child_past_its_finish_bound_is_sampled_then_ended(tmp: string)
  local diagnostics = tmp .. "/logs"
  Fixture.mkdir(diagnostics)
  Process.supervised(function(active: Process.Fleet)
    local child = Process.start("slow", { "/bin/sh", "-c", "exec sleep 30" }, tmp, Fixture.environment(), diagnostics)
    Process.adopt(active, child)
    local result = Process.finish(child, 200 * 1000000)
    assert(result.timed_out and not result.ok, "the child was not ended for its bound")
    local text = Fixture.read(diagnostics .. "/slow.sample")
    assert(text:find("slow: timed out", 1, true) == 1, text)
  end)
end
