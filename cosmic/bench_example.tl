--- Worked examples for [`cosmic.bench`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table. The timings are
--- written here, so what each prints is the same on every host.

local Bench = require("cosmic.bench")
local Json = require("cosmic.json")

local record Example
end

--- The body of a bench, which a test file holds as `local function
--- bench_decode(b: Bench.B)` for `cosmic test --bench` to time. The text is
--- made before `reset`, so its cost is not counted. Here it is called as
--- the runner calls it, with an `n` of 3.
function Example.b()
  local decoded = 0
  local function bench_decode(b: Bench.B)
    local text = "[" .. string.rep("1,", 99) .. "1]"
    b.bytes = #text
    b.reset()
    for _ = 1, b.n do
      local _ = assert(Json.decode_array(text))
      decoded = decoded + 1
    end
  end
  local resets = 0
  local b: Bench.B = { n = 3, bytes = 0, dir = "", reset = function() resets = resets + 1 end }
  bench_decode(b)
  print(decoded, resets, b.bytes) -- 3  1  201
  assert(decoded == 3 and resets == 1 and b.bytes == 201)
end

--- The samples of a program that times its own work, in ns per operation,
--- with their fastest and median, as a line of a table and as JSON.
function Example.timing()
  local timing = Bench.timing("parse", 1000, { 52, 50, 61, 51 }, 200)
  print(timing.best, timing.median) -- 50  51.5
  assert(timing.best == 50 and timing.median == 51.5)
  local line = Bench.line(timing, 8)
  print(line)
  assert(line == "parse            50.0 ns/op  (median 51.5, n=1000)  4.000 GB/s", line)
  local record = assert(Json.decode_object(Bench.record(timing)))
  assert(record["name"] == "parse" and record["rounds"] == 4 and record["gb_per_s"] == 4)
end

--- Two versions of the same work, timed in rounds that alternate, so what
--- slows the host for a while slows both. The verdict is "same" unless the
--- whole 95% band is on one side of 1.
function Example.compare()
  local old = Bench.timing("parse", 1000, { 100, 104, 101, 110, 102, 100 })
  local new = Bench.timing("parse", 1000, { 80, 83, 81, 87, 82, 81 })
  local compared = Bench.compare(old, new)
  print(compared.verdict, compared.ratio) -- faster  0.8
  assert(compared.verdict == "faster" and compared.ratio == 0.8)
  print(Bench.compared_header(6, 24))
  print(Bench.compared_line(compared, 24))
  local noisy = Bench.timing("parse", 1000, { 80, 120, 95, 115, 99, 101 })
  assert(Bench.compare(old, noisy).verdict == "same")
end

return Example
