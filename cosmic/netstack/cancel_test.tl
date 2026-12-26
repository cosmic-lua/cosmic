--- A cancelled task's accept, receive and read on a stack fail though something
--- is queued, which they leave, and a loop that always has something
--- queued gives other tasks the turn to cancel it.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Poll = require("cosmic.poll")

--- How many connections, datagrams or bytes are queued.
local QUEUED <const> = 20

--- Something queued at a stack: `take` takes one, waiting for it, and
--- `put` queues one more.
local record Queue
  take: function(wait_ns?: integer): (true) | (nil, Failure)
  put: function()
end

--- Runs `body` with a listener's queue, then with a UDP socket's, then with a connection's bytes.
local function each(body: function(q: Queue))
  Poll.run(function()
    local stacks: mut {string: Netstack.Stack} = {}
    local a = assert(Netstack.new({
      addresses = { "100.64.0.1" }, output = NetstackFixture.whole(function(packet: string)
        stacks["b"]!:input(packet)
      end),
    }))
    local b = assert(Netstack.new({
      addresses = { "100.64.0.2" }, output = NetstackFixture.whole(function(packet: string)
        a:input(packet)
      end),
    }))
    stacks["b"] = b
    local listener = assert(b:listen(80, { timeout_ns = Clock.seconds(5) }))
    body({
      take = function(wait_ns?: integer): (true) | (nil, Failure)
        local conn, why = listener:accept(wait_ns)
        if conn == nil then return nil, why end
        return true
      end,
      put = function() assert(a:dial("100.64.0.2", 80, { timeout_ns = Clock.seconds(5) })) end,
    })
    local receiver = assert(b:datagram(53))
    local sender = assert(a:datagram(0))
    body({
      take = function(wait_ns?: integer): (true) | (nil, Failure)
        local packet, why = receiver:receive(wait_ns)
        if packet == nil then return nil, why end
        return true
      end,
      put = function() assert(sender:send("queued", Net.udp("100.64.0.2", 53))) end,
    })
    local server = assert(b:listen(81, { timeout_ns = Clock.seconds(5) }))
    local writer = assert(a:dial("100.64.0.2", 81, { timeout_ns = Clock.seconds(5) }))
    local reader = assert(server:accept())
    body({
      take = function(wait_ns?: integer): (true) | (nil, Failure)
        reader:set_timeout(wait_ns or Clock.seconds(5))
        local byte, why = reader:read(1)
        if byte == nil then return nil, why end
        return true
      end,
      put = function() assert(writer:write("q")) end,
    })
    a:close()
    b:close()
  end)
end

local function test_a_cancelled_task_leaves_what_is_queued()
  each(function(q: Queue)
    q.put()
    local kind = ""
    local task = Poll.spawn(function()
      local slept, _ = Clock.sleep(Clock.seconds(5))
      assert(not slept)
      local ok, why = q.take()
      assert(ok == nil, "a cancelled task took one")
      kind = why.kind
    end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
    assert(q.take(0))
  end)
end

--- One whose wait has ended, but that is cancelled before it goes on, too.
local function test_a_task_cancelled_as_one_comes_leaves_it()
  each(function(q: Queue)
    local kind = ""
    local task = Poll.spawn(function()
      local ok, why = q.take()
      assert(ok == nil, "a cancelled task took one")
      kind = why.kind
    end)
    assert(Clock.sleep(0))
    q.put()
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
    assert(q.take(0))
  end)
end

local function test_a_loop_that_never_waits_can_be_cancelled()
  each(function(q: Queue)
    for _ = 1, QUEUED do
      q.put()
    end
    local kind = ""
    local task = Poll.spawn(function()
      for _ = 1, QUEUED do
        local ok, why = q.take()
        if ok == nil then
          kind = why.kind
          return
        end
        -- Work that waits for nothing, far longer in all than a task may hold the run.
        local began = Clock.monotonic_ns()
        while Clock.monotonic_ns() - began < Clock.ms(5) do end
      end
    end)
    assert(Clock.sleep(Clock.ms(1)))
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
  end)
end
