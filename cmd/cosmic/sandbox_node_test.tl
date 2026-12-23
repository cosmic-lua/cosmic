--- `cosmic sandbox --tailnet-node`'s node (cmd/cosmic/sandbox_node.tl), over a
--- stand-in: held by one run at a time, up before the program starts, closed
--- after it, and refused where a grant would show its keys.

local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local type TsNode = require("cosmic.tailscale.node")
local Test = require("cosmic.test")
local sandbox_node = require("cmd.cosmic.sandbox_node")
local shared = require("cmd.cosmic.tailnet_run")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" } }

--- What was done, in order.
local class Seen
  what: mut {string}

  function add(self, text: string)
    self.what[#self.what + 1] = text
  end
end

local class StandIn is sandbox_node.Joining
  seen: Seen
  refusal?: string

  function up(self, _timeout_ns?: integer): (true) | (nil, Failure)
    local refusal = self.refusal
    if refusal ~= nil then return nil, Failure.new(refusal) end
    self.seen:add("up")
    return true
  end

  function close(self)
    self.seen:add("close")
  end

  function status(self): (TsNode.Status) | (nil, Failure)
    return nil, Failure.new("unasked")
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("unasked")
  end
end

--- A node whose sign-in never comes, in a process sent SIGTERM.
local class Waiting is sandbox_node.Joining
  seen: Seen

  function up(self, _timeout_ns?: integer): (true) | (nil, Failure)
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    local slept, why = Clock.sleep(Clock.seconds(60))
    if slept == nil then
      self.seen:add(why.kind)
      return nil, why
    end
    return true
  end

  function close(self)
    self.seen:add("close")
  end

  function status(self): (TsNode.Status) | (nil, Failure)
    return nil, Failure.new("unasked")
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("unasked")
  end
end

--- Runs a program that exits 4 through a node kept in `state`, where
--- `granted` is granted: its code, why there was none, and what was done.
--- `joining` is called as the node is made.
local function through(state: string, granted: {string}, refusal?: string, joining?: function()): integer?, string, string
  local seen: Seen = { what = {} }
  local told: function(line: string) = function(_: string) end
  local result, why = sandbox_node.with{
    state = state, granted = granted, late = true,
    say = function(line: string) seen:add(line) end,
    run = function(_node: TsNode.Dialer, _failed: sandbox_node.Failed): Child.Result?, string
      told("mid-run")
      seen:add("run")
      assert(Poll.in_task(), "a start that routes runs in a task")
      local taken, held = shared.lock(state)
      assert(taken == nil and shared.taken(held), "the node was not held for the run")
      return { code = 4, ok = false, timed_out = false, captured = {}, truncated = false }, ""
    end,
    make = function(dir: string, say: function(line: string)): sandbox_node.Joining
      assert(dir == assert(sys.realpath(state)), dir)
      told = say
      say("joining")
      if joining ~= nil then joining() end
      local node: StandIn = { seen = seen, refusal = refusal }
      return node
    end,
  }
  return if result ~= nil then result.code else nil end, why, table.concat(seen.what, " ")
end

local function test_a_node_is_up_before_the_program_and_closed_after_it(tmp: string)
  local code, _, what = through(tmp .. "/node", {})
  -- What the node says as the program runs waits for its end.
  assert(code == 4 and what == "joining up run close mid-run", what)
  assert((assert(sys.stat(tmp .. "/node")).mode & 0x1ff) == 0x1c0, "the keys' directory is not its user's alone")
  -- Let go: the next run has it.
  assert(through(tmp .. "/node", {}) == 4)
end

--- Why the node made no connection is said as the node's own line, once
--- each, and no more of them than are kept.
local function test_a_connection_not_made_is_said(tmp: string)
  local lines: mut {string} = {}
  local told: function(line: string) = function(_: string) end
  local result, why = sandbox_node.with{
    state = tmp .. "/node", granted = {}, late = true, say = function(line: string)
      lines[#lines + 1] = line
    end,
    run = function(_node: TsNode.Dialer, failed: sandbox_node.Failed): Child.Result?, string
      -- The node's own lines, past what is kept of them, leave these their room.
      for i = 1, 150 do
        told("line " .. tostring(i))
      end
      for _ = 1, 2 do
        failed("db\27[2J", 5432, Failure.new("no peer"))
      end
      assert(#lines == 0, "said while the program has the terminal")
      for i = 1, 200 do
        failed("db", i, Failure.new("no peer"))
        failed("db" .. tostring(i), 5432, Failure.new("no peer"))
      end
      return { code = 0, ok = true, timed_out = false, captured = {}, truncated = false }, ""
    end,
    make = function(_dir: string, say: function(line: string)): sandbox_node.Joining
      told = say
      local node: StandIn = { seen = { what = {} }, refusal = nil }
      return node
    end,
  }
  assert(result ~= nil, why)
  assert(#lines == 100 + 21 + 1, tostring(#lines))
  assert(lines[101] == "the tailnet node made no connection to db?[2J port 5432: no peer", lines[101])
  assert(lines[102] == "the tailnet node made no connection to db port 1: no peer", lines[102])
  assert(lines[121]!:find("left out here", 1, true) ~= nil, lines[121])
end

local function test_a_node_that_does_not_join_starts_nothing(tmp: string)
  local code, why, what = through(tmp .. "/node", {}, "no such key")
  assert(code == nil and what == "joining close", what)
  assert(why == "the tailnet node of " .. tmp .. "/node: no such key", why)
end

--- A signal the caller's guard caught before this node's own opened ends the run: the wait for a sign-in would not see it.
local function test_a_signal_from_before_the_node_starts_nothing(tmp: string)
  local result, why = sandbox_node.with{
    state = tmp .. "/node", granted = {}, late = true,
    say = function(line: string) error("said " .. line) end,
    run = function(_node: TsNode.Dialer, _failed: sandbox_node.Failed): Child.Result?, string
      error("ran")
    end,
    ended = function(): integer return sys.SIGTERM end,
    make = function(_dir: string, _say: function(line: string)): sandbox_node.Joining
      error("made a node")
    end,
  }
  assert(result ~= nil and result.signal == sys.SIGTERM, why)
end

local function test_a_node_another_process_runs_is_refused(tmp: string)
  local lock = assert(shared.lock(tmp .. "/node"))
  local code, why, what = through(tmp .. "/node", {})
  assert(code == nil and what == "" and why:find("another process runs it", 1, true) ~= nil, why)
  assert(sys.close(lock))
end

--- A grant at the keys, above them, of one of them, or by a link.
local function test_a_grant_that_shows_the_keys_is_refused(tmp: string)
  local state = tmp .. "/data/node"
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(sys.symlink(tmp .. "/data", tmp .. "/link"))
  assert(through(state, { tmp .. "/other", tmp .. "/none" }) == 4)
  for _, path in ipairs({ state, tmp .. "/data", tmp .. "/link", tmp, state .. "/lock" }) do
    local code, why, what = through(state, { tmp .. "/other", path })
    assert(code == nil and what == "", path)
    assert(why:find("the grant of " .. path .. " would show the program its keys", 1, true) ~= nil, why)
  end
  assert(through(state, {}) == 4, "a refused run kept the node")
end

--- A path that shows the keys only once the node is made is found as well.
local function test_a_link_made_while_the_node_joins_is_refused(tmp: string)
  local state, late = tmp .. "/node", tmp .. "/late"
  local code, why, what = through(state, { late }, nil, function()
    assert(sys.symlink(state, late))
  end)
  assert(code == nil and what == "joining up close", what)
  assert(why:find("the grant of " .. late .. " would show", 1, true) ~= nil, why)
end

--- A signal as the node waits for its sign-in ends the wait, not this
--- process, which has files to remove.
local function test_a_signal_ends_the_wait_for_a_sign_in(tmp: string)
  local seen: Seen = { what = {} }
  local waiting: Waiting = { seen = seen }
  local result, why = sandbox_node.with{
    state = tmp .. "/node", granted = {}, late = false, say = function(_: string) end,
    run = function(_node: TsNode.Dialer, _failed: sandbox_node.Failed): Child.Result?, string
      return nil, "it ran"
    end,
    make = function(_dir: string, _say: function(line: string)): sandbox_node.Joining
      return waiting
    end,
  }
  assert(result ~= nil, why)
  assert(result.signal == sys.SIGTERM and result.code == nil, tostring(result.signal))
  assert(table.concat(seen.what, " ") == "cancelled close", table.concat(seen.what, " "))
  assert(sys.close(assert(shared.lock(tmp .. "/node"))))
end

--- A run that raises lets the node go.
local function test_a_run_that_raises_closes_the_node(tmp: string)
  local seen: Seen = { what = {} }
  Test.raises(function()
    local _, _ = sandbox_node.with{
      state = tmp .. "/node", granted = {}, late = false, say = function(_: string) end,
      run = function(_node: TsNode.Dialer, _failed: sandbox_node.Failed): Child.Result?, string
        error("a fault")
      end,
      make = function(_dir: string, _say: function(line: string)): sandbox_node.Joining
        local node: StandIn = { seen = seen, refusal = nil }
        return node
      end,
    }
  end, "a fault")
  assert(table.concat(seen.what, " ") == "up close", table.concat(seen.what, " "))
  assert(sys.close(assert(shared.lock(tmp .. "/node"))))
end
