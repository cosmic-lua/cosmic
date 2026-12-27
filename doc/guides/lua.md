# coming from lua

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

cosmic reads Lua 5.5 with types. Most Lua means the same thing here as
in Lua. This page lists the rules you meet first when you know Lua.
`cosmic docs language` has the whole set, and `cosmic docs <code>`
explains the code an error names.

When cosmic accepts a program that runs to completion in Lua, the
program produces the same result as in Lua or raises an error. Two
things about how cosmic runs a program differ: `print` writes the items
of a table, and cosmic calls a function that the file returns.

## types on what a function takes and returns

A parameter has a type, and so has a result. A local takes the type of
its value. `T?` may be nil: test it before you use it, or write `x!`,
which raises where `x` is nil.

```teal
local function port_of(line: string): integer?
  return math.tointeger(tonumber(line:match("^port=(%d+)$")))
end

local port = port_of("port=80")
if port ~= nil then
  print(port + 1)
end
print(port_of("port=443")! + 1)
```

```output
81
444
```

## what is written is mut

`{T}` is an array and `{K: V}` is a map. Both are read-only by default:
declare one `mut` if the program writes to it. Declare a field `mut` too
if the program assigns to it after creating the value. An element read
by index may be nil. In an `ipairs` loop, the value is never nil. An
array has no holes: append with `out[#out + 1] = x`, and use a map
`{integer: T}` when the keys come in another order.

```teal
local function squares(xs: {integer}): {integer}
  local out: mut {integer} = {}
  for _, x in ipairs(xs) do
    out[#out + 1] = x * x
  end
  return out
end

local all = squares({ 1, 2, 3 })
print(#all, all[3]! + 1)
```

```output
3	10
```

## a class in place of setmetatable

A class declares its fields and its methods. Its value is a table
literal typed as the class: that type gives the literal its methods, so
there is no `setmetatable` and no `__index`. A literal gives each field
but those written `name?: T`. A record is the same without methods.

```teal file=counter.tl
local class Counter
  name: string
  mut n: integer

  function add(self, k: integer)
    self.n = self.n + k
  end
end

function Counter.new(name: string): Counter
  local c: Counter = { name = name, n = 0 }
  return c
end

local c = Counter.new("hits")
c:add(2)
print(c.name, c.n)
```

```sh
cosmic counter.tl
```

```output
hits	2
```

## expressions say what they mean

- `c and a or b` is `if c then a else b end`, which is an expression.
- `..` takes strings: `"n=" .. tostring(n)`.
- A condition is a boolean or a value that may be nil. A number and a
  string are always true in Lua, so write the test: `#xs > 0`,
  `s ~= ""`. For a `boolean?`, compare it explicitly: `b == true`.
- `and` mixed with `or` requires parentheses.
- A row of several values is a record type,
  `{name: string, n: integer}`.
- A call takes no types: `local q: Queue<integer> = Queue.new()`, not
  `Queue.new<integer>()`.

```teal
local xs = { 4, 5 }
local size = if #xs > 1 then "many" else "few" end
print("n=" .. tostring(#xs) .. " " .. size)
```

```output
n=2 many
```

## what else Lua has and cosmic has not

- Integer arithmetic raises an error where Lua wraps.
  [`cosmic.number`] has the functions that wrap on purpose.
- There is no `io` and no `os`: see [`cosmic.fs`], [`cosmic.time`] and
  [`cosmic.child`].
- There is no `goto`: write `continue`. There are no globals, no long
  comments and no call of a bare string (`f "x"`).
- `global` is not the name of a variable, as in Lua 5.5.

[`cosmic.child`]: ../../cosmic/child/init.tl
[`cosmic.fs`]: ../../cosmic/fs.tl
[`cosmic.number`]: ../../cosmic/number.tl
[`cosmic.time`]: ../../cosmic/time.tl
