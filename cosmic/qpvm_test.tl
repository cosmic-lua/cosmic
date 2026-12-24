local Bench = require("cosmic.bench")

local class Counter
  mut n: integer
  function add(self, k: integer): integer
    self.n = self.n + k
    return self.n
  end
end

local function bench_vm_loop(b: Bench.B)
  local x = 0
  for _ = 1, b.n do
    for i = 1, 1000 do x = x + (i & 3) end
  end
  assert(x > 0)
end

local function bench_vm_sieve(b: Bench.B)
  for _ = 1, b.n do
    local flags: mut {integer: boolean} = {}
    for i = 2, 2000 do flags[i] = true end
    local count = 0
    for i = 2, 2000 do
      if flags[i] == true then
        count = count + 1
        local k = i + i
        while k <= 2000 do
          flags[k] = false
          k = k + i
        end
      end
    end
    assert(count == 303)
  end
end

local function fib(n: integer): integer
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end

local function bench_vm_fib_20(b: Bench.B)
  for _ = 1, b.n do assert(fib(20) == 6765) end
end

local function bench_vm_methods(b: Bench.B)
  local c: Counter = { n = 0 }
  for _ = 1, b.n do
    for i = 1, 1000 do local _ = c:add(i & 1) end
  end
end

local function bench_vm_bytes(b: Bench.B)
  local text = ("some text, 123 words;"):rep(50)
  for _ = 1, b.n do
    local words, inside = 0, false
    for i = 1, #text do
      local c = text:byte(i) or 0
      local letter = (c >= 97 and c <= 122) or (c >= 48 and c <= 57)
      if letter and not inside then words = words + 1 end
      inside = letter
    end
    assert(words > 0)
  end
end

local function bench_vm_float(b: Bench.B)
  for _ = 1, b.n do
    local x, y = 0.0, 0.0
    for i = 1, 1000 do
      x, y = x * x - y * y + 0.1, 2.0 * x * y + 0.1 / i
    end
    assert(x == x)
  end
end
