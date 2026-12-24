local Bench = require("cosmic.bench")
local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "system" }, grants = { { calls = "nest" } } }

local function lines_text(): string
  local parts: mut {string} = {}
  for i = 1, 16384 do
    parts[i] = ("line %d of the log, with some words"):format(i)
  end
  return table.concat(parts, "\n") .. "\n"
end
local TEXT <const> = lines_text()

local function records(): Json.Value
  local rows: mut {Json.Value} = {}
  for i = 1, 200 do
    rows[i] = { id = i, name = "user " .. tostring(i), tags = { "a", "b", "c" }, at = { x = i, y = i + 1 } }
  end
  return { rows = rows }
end

local function bench_split_fields(b: Bench.B)
  for _ = 1, b.n do
    local _ = String.split("2026-12-24,GET,/index.html,200,1532,curl", ",")
  end
end

local function bench_split_lines(b: Bench.B)
  b.bytes = #TEXT
  for _ = 1, b.n do
    local _ = String.split(TEXT, "\n")
  end
end

local function bench_lines(b: Bench.B)
  b.bytes = #TEXT
  for _ = 1, b.n do
    local count = 0
    for line in String.lines(TEXT) do
      count = count + #line
    end
  end
end

local function bench_lines_short(b: Bench.B)
  for _ = 1, b.n do
    for _ in String.lines("Host: example.com\nAccept: */*\n") do
    end
  end
end

local function bench_trim_short(b: Bench.B)
  for _ = 1, b.n do
    local _ = String.trim("  example.com ")
  end
end

local function bench_as_utf8_bad(b: Bench.B)
  local text = ("abc\xffdef "):rep(1000)
  for _ = 1, b.n do
    local _ = String.as_utf8(text)
  end
end

local function bench_json_to_value(b: Bench.B)
  local v = records()
  b.reset()
  for _ = 1, b.n do
    local got, _ = Json.to_value(v)
    if got == nil then error("none") end
  end
end

local function bench_json_select_descend(b: Bench.B)
  local v, q = records(), assert(Json.query("$..id"))
  b.reset()
  for _ = 1, b.n do
    assert(Json.select(v, q))
  end
end

local function bench_json_select_wild(b: Bench.B)
  local v, q = records(), assert(Json.query("$.rows[*].name"))
  b.reset()
  for _ = 1, b.n do
    assert(Json.select(v, q))
  end
end

local function bench_json_set(b: Bench.B)
  local v = records()
  b.reset()
  for _ = 1, b.n do
    local got, _ = Json.set(v, { "rows", 100, "at", "x" }, 5)
    if got == nil then error("none") end
  end
end

local function bench_json_get_4(b: Bench.B)
  local v = records()
  b.reset()
  for _ = 1, b.n do
    local got, _ = Json.get(v, { "rows", 100, "at", "x" })
    if got == nil then error("none") end
  end
end

local function bench_json_get_each_of_2000(b: Bench.B)
  local v, _ = Json.decode("[" .. ('{"name":"n"},'):rep(1999) .. '{"name":"n"}]')
  b.reset()
  for _ = 1, b.n do
    for i = 1, 2000 do
      local got, _ = Json.get(v, { i, "name" })
      if got ~= "n" then error("none") end
    end
  end
end

local function bench_json_query(b: Bench.B)
  for _ = 1, b.n do
    assert(Json.query("$.rows[3]['at'].x"))
  end
end

local function bench_json_diff(b: Bench.B)
  local v, w = records(), records()
  b.reset()
  for _ = 1, b.n do
    local _ = Json.diff(v, w)
  end
end

local function bench_tostring_integers(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i)
  end
end

local function bench_format_d(b: Bench.B)
  for i = 1, b.n do
    local _ = ("row %d of 5"):format(i)
  end
end

local function bench_tostring_floats(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i * 0.01)
  end
end

local function bench_tostring_whole_floats(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i * 2.0)
  end
end

local function bench_poll_run_empty(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function() end)
  end
end

local function bench_spawn_join_1000(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function()
      local tasks: mut {Poll.Task} = {}
      for i = 1, 1000 do
        tasks[i] = Poll.spawn(function() end)
      end
      for _, t in ipairs(tasks) do
        assert(t:join())
      end
    end)
  end
end

local function bench_sleepers_1000(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function()
      for i = 1, 1000 do
        Poll.spawn(function() assert(Clock.sleep(i * 1000)) end)
      end
    end)
  end
end

local function bench_kill_1000(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function()
      local n = Poll.notifier()
      local tasks: mut {Poll.Task} = {}
      for i = 1, 1000 do
        tasks[i] = Poll.spawn(function() local _, _ = n:wait() end)
      end
      assert(Clock.sleep(1))
      for _, t in ipairs(tasks) do
        t:kill()
      end
    end)
  end
end

local function bench_channel_1000(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function()
      local c: Channel.Queue<integer> = Channel.new({ capacity = 16 })
      Poll.spawn(function()
        for i = 1, 1000 do
          assert(c:send(i))
        end
        c:close()
      end)
      while true do
        local got, _ = c:receive()
        if got == nil or got == false then break end
      end
    end)
  end
end

local function bench_fd_lines(b: Bench.B)
  local path = Fs.temp_dir() .. "/lines"
  local w = assert(Stream.create(path))
  assert(w:write(TEXT))
  assert(w:close())
  b.bytes = #TEXT
  b.reset()
  for _ = 1, b.n do
    local r = assert(Stream.open(path))
    local count = 0
    for _ in Stream.lines(r):each() do
      count = count + 1
    end
    assert(r:close())
  end
end

local function bench_fd_read_all(b: Bench.B)
  local path = Fs.temp_dir() .. "/lines"
  local w = assert(Stream.create(path))
  assert(w:write(TEXT))
  assert(w:close())
  b.bytes = #TEXT
  b.reset()
  for _ = 1, b.n do
    local r = assert(Stream.open(path))
    assert(Stream.read_all(r))
    assert(r:close())
  end
end

local function bench_small_writes_10000(b: Bench.B)
  local fd = assert(sys.open("/dev/null", sys.O_WRONLY))
  for _ = 1, b.n do
    local w = Stream.to_fd(fd)
    for _ = 1, 10000 do
      assert(w:write("one line of output\n"))
    end
  end
  assert(sys.close(fd))
end

local function bench_child_true(b: Bench.B)
  for _ = 1, b.n do
    assert(Child.run({ "/bin/true" }, { timeout_ns = Clock.seconds(10) }))
  end
end

local function bench_child_capture(b: Bench.B)
  for _ = 1, b.n do
    assert(Child.run({ "/bin/true" }, { timeout_ns = Clock.seconds(10), stdout = "capture", stderr = "capture" }))
  end
end

local function bench_child_policy(b: Bench.B)
  for _ = 1, b.n do
    assert(Child.run({ "/bin/true" }, { timeout_ns = Clock.seconds(10), stdout = "capture", stderr = "capture",
      policy = { grants = { { profile = "system" } } } }))
  end
end

local function bench_child_capture_8_mib(b: Bench.B)
  b.bytes = 8 << 20
  for _ = 1, b.n do
    assert(Child.run({ "/usr/bin/head", "-c", "8388608", "/dev/zero" },
      { timeout_ns = Clock.seconds(10), stdout = "capture", capture_limit = 16 << 20 }))
  end
end

local function bench_child_input_8_mib(b: Bench.B)
  local input = ("x"):rep(8 << 20)
  b.bytes = #input
  b.reset()
  for _ = 1, b.n do
    assert(Child.run({ "/bin/cat" }, { timeout_ns = Clock.seconds(10), input = input, stdout = "capture",
      capture_limit = 16 << 20 }))
  end
end
