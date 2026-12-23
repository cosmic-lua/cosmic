--- Benches of the VM's integer arithmetic, for the experiment that makes an overflow raise (not to land).

local Bench = require("cosmic.bench")

--- 8 additions, 4 of a constant and 4 of a register, an operation.
local function bench_add(b: Bench.B)
  local x, y = 1, 3
  for _ = 1, b.n do
    x = x + y
    x = x + 1
    x = x + y
    x = x + 1
    x = x + y
    x = x + 1
    x = x + y
    x = x + 1
  end
  assert(x > 0)
end

--- 4 additions and 4 subtractions of registers an operation.
local function bench_sub(b: Bench.B)
  local x, y, z = 1, 3, 5
  for _ = 1, b.n do
    x = x + y
    x = x - z
    x = x + z
    x = x - y
    x = x + y
    x = x - z
    x = x + z
    x = x - y
  end
  assert(x > 0)
end

--- 8 multiplications an operation, 4 of a constant and 4 of a register.
local function bench_mul(b: Bench.B)
  local x, y, z = 1, 3, 5
  local out = 0
  for _ = 1, b.n do
    x = y * z
    out = x * 7
    x = z * y
    out = x * 9
    x = y * y
    out = x * 7
    x = z * z
    out = x * 9
  end
  assert(out >= 0)
end

--- The additive congruence of a small random number generator, an operation.
local function bench_lcg(b: Bench.B)
  local x = 1
  for _ = 1, b.n do x = (x * 1103515245 + 12345) % 2147483648 end
  assert(x >= 0)
end

--- The sum and a scan of a list of 1000 integers, an operation.
local function bench_sum_of_1000(b: Bench.B)
  local list: mut {integer} = {}
  for i = 1, 1000 do list[i] = i end
  local total = 0
  for _ = 1, b.n do
    total = 0
    local i = 1
    while i <= 1000 do
      total = total + (list[i] or 0)
      i = i + 1
    end
  end
  assert(total == 500500 or b.n == 0)
end

--- The recursive Fibonacci of 20, an operation: calls, comparisons, additions and subtractions.
local function fib(n: integer): integer
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end

local function bench_fib_20(b: Bench.B)
  for _ = 1, b.n do assert(fib(20) == 6765) end
end
