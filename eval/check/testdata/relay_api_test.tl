--- The relay task's hidden API test: eval/check/grade.tl runs it
--- against a copy of a solver's project, never shown to the solver.
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local relay = require("relay")

Test.policy{ loopback = { "127.0.0.1" } }

--- Both ends of a fresh loopback connection: the one that connected
--- and the one accepted.
local function pair(): Net.Conn, Net.Conn
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local near = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(5) }))
  local far = assert(listener:accept(Clock.seconds(5)))
  far:set_timeout(Clock.seconds(5))
  assert(listener:close())
  return near, far
end

--- What `conn` sends next, or nil once it ends, and "" for an end that
--- is no failure.
local function read_of(conn: Net.Conn): string?, string
  local chunk, trouble = conn:read()
  if chunk is string then return chunk, "" end
  return nil, if chunk == false then "" else tostring(trouble) end
end

--- Reads `conn` until `n` bytes have come or it ends.
local function read_n(conn: Net.Conn, n: integer): string, string
  local got = ""
  while #got < n do
    local chunk, trouble = read_of(conn)
    if chunk == nil then return got, trouble end
    got = got .. chunk
  end
  return got, "ok"
end

--- What pipe answered, once it has.
local record Answered
  mut value?: relay.Stats
end

--- Runs `body` with a pipe between two pairs, `client` the far end of
--- `a` and `target` the far end of `b`, and returns what pipe
--- returned.
local function piped(options: relay.Options,
                     body: function(client: Net.Conn, target: Net.Conn)): relay.Stats
  local stats: Answered = {}
  Poll.run(function()
    local client, a = pair()
    local target, b = pair()
    local task = Poll.spawn(function()
      stats.value = relay.pipe(a, b, options)
    end)
    body(client, target)
    assert(task:join(Clock.seconds(5)), "pipe did not return once both ways ended")
    local _, _ = client:close()
    local _, _ = target:close()
  end)
  return (assert(stats.value, "pipe answered no stats"))
end

local function test_pipe_copies_both_ways_through_half_closes()
  local stats = piped({}, function(client: Net.Conn, target: Net.Conn)
    assert(client:write("hello"))
    assert(read_n(target, 5) == "hello", "a to b")
    assert(target:write("world!"))
    assert(read_n(client, 6) == "world!", "b to a")
    assert(client:shutdown("write"))
    local more, ended = read_of(target)
    assert(more == nil and ended == "", "a's half-close did not reach b")
    assert(target:write("late"))
    assert(read_n(client, 4) == "late", "b to a after a's half-close")
    assert(target:close())
    local last, done = read_of(client)
    assert(last == nil and done == "", "b's close did not reach a")
  end)
  assert(stats.up == 5 and stats.down == 10, "up " .. tostring(stats.up) .. ", down " ..
      tostring(stats.down))
  assert(stats.idle == false, "idle")
end

local function test_pipe_lets_b_speak_first()
  local stats = piped({}, function(client: Net.Conn, target: Net.Conn)
    assert(target:write("banner"))
    assert(target:shutdown("write"))
    local got, ended = read_n(client, 100)
    assert(got == "banner" and ended == "", "got '" .. got .. "' (" .. ended .. ")")
    assert(client:write("reply"))
    assert(client:shutdown("write"))
    assert(read_n(target, 100) == "reply", "a after b's half-close")
  end)
  assert(stats.up == 5 and stats.down == 6, "up " .. tostring(stats.up) .. ", down " ..
      tostring(stats.down))
end

local function test_pipe_ends_a_quiet_pair_at_its_idle_limit()
  local started = Clock.monotonic_ns()
  local stats = piped({ idle_ns = Clock.ms(200) }, function(client: Net.Conn, target: Net.Conn)
    assert(client:write("x"))
    assert(read_n(target, 1) == "x")
    local more, ended = read_of(client)
    assert(more == nil and ended == "", "the idle pair was not closed")
    local other, done = read_of(target)
    assert(other == nil and done == "", "the idle pair's other side was not closed")
  end)
  local took = (Clock.monotonic_ns() - started) // Clock.ms(1)
  assert(stats.idle == true and stats.up == 1 and stats.down == 0, "stats")
  assert(took >= 150 and took < 2000, "closed after " .. tostring(took) .. " ms")
end

local function test_pipe_keeps_a_busy_pair_past_its_idle_limit()
  local stats = piped({ idle_ns = Clock.ms(200) }, function(client: Net.Conn, target: Net.Conn)
    for _ = 1, 6 do
      assert(client:write("a"))
      assert(read_n(target, 1) == "a", "a byte was lost")
      assert(Clock.sleep(Clock.ms(100)))
    end
    assert(client:close())
    assert(target:close())
  end)
  assert(stats.idle == false and stats.up == 6, "stats")
end

local function test_pipe_moves_megabytes_whole()
  local data = string.rep("0123456789abcdef", 128 * 1024)
  local got = { value = "" }
  local stats = piped({}, function(client: Net.Conn, target: Net.Conn)
    local writer = Poll.spawn(function()
      assert(client:write(data))
      assert(client:shutdown("write"))
    end)
    local ended: string
    got.value, ended = read_n(target, #data + 1)
    assert(ended == "", "the end did not follow the data: " .. ended)
    assert(writer:join(Clock.seconds(5)))
    assert(target:close())
  end)
  assert(got.value == data, tostring(#got.value) .. " bytes of " .. tostring(#data))
  assert(stats.up == #data, "up " .. tostring(stats.up))
end
