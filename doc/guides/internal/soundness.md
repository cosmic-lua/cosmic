# soundness record

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

This record lists the programs known to pass `cosmic check` and still
hold a value that its declared type does not allow. Each open hole has a
program and what it prints. The build runs them, so a change that closes
a hole fails this doc until the hole moves to [closed](#closed).

A program that passes the checker is meant to hold no value that breaks
its declared type. The holes here are where that is known to be false.
The checker trusts three things without proof, and each can hide more
holes: the C binding declarations, the Lua library declarations
([`lang/stdlib.d.tl`], [`lang/prelude.d.tl`]), and the findings that the
tree's markers hold. A program needs no marker to meet a false
declaration, so each known false declaration has a section.
[`doc/design.md`] has the rules of the language.

## add a hole

1. Write the smallest program that the checker accepts. Let it give a
   value to a local, a parameter or a return of a declared type, and
   print the value's `type` or `math.type`.
2. Add a section to [open](#open) with its cause, its program and what
   it prints. Name the hole by its cause: two programs with one cause
   are one hole.
3. Log a todo, and name it in the section.

When a change closes a hole, move its section to [closed](#closed), say
the rule that holds now, and show what the program does. A program that
the checker refuses prints nothing and exits 4. Show beside it a program
that differs in one expression and is accepted, so that the refusal is
for the hole and nothing else.

## what a checked run finds

A checked run (`cosmic test --check-types`) finds a false type in these
places:

- where a test narrowed a place
- at a typed parameter
- at a `local` declaration that has a type or takes what a Lua library
  function returns
- at most returns and writes of a record's field

[`doc/testing.md`] has the limits. Of the open programs:

- It reports the computed pattern, and fails nothing.
- It misses the chunk of `load`, because Lua loaded at run time is not
  checked.

## open

### a position capture of a computed pattern is an integer

Todo `lang-computed-pattern-captures`. The checker types the captures of
a literal pattern. Those of any other pattern are declared strings, and
`()` captures an integer. `string.find`, `gmatch` and `gsub` do the
same.

```teal file=position_capture.tl
local function first(text: string, pattern: string): string
  return text:match(pattern) or ""
end

print(math.type(first("ab", "()b")))
```

```sh
cosmic position_capture.tl
```

```output
integer
```

### a chunk of load writes a field of any type

Todo `lang-load-chunk-writes-what-it-is-given`. `load` runs Lua that
nothing checks, and the function that it returns takes `...: any`. So the
chunk can write a value of any type into a record that is passed to it.

```teal file=load_write.tl
local record Count
  mut n: integer
end

local count: Count = { n = 1 }
local run, why = load("local count = ... count.n = 'x'")
if run == nil then
  print(why)
else
  run(count)
end
print(type(count.n))
```

```sh
cosmic load_write.tl
```

```output
string
```

## closed

### a loop fills an optional parameter that a type hides

A `for` loop calls its iterator with the state and the last first value,
even when the iterator is declared to take nothing. So a function with
an optional second parameter is not a `function(): T?` unless that
parameter takes what the function returns. A function type whose one
parameter takes no nil may hide a second parameter, so a loop over a
value of that type is refused, including a module function `M.step`. A
loop over a `local function`, or over a `local` given a function literal
with no type, sees each parameter.

```teal file=hidden_parameter.tl
local n = 0
local function step(_state?: string, last?: string): integer?
  if last ~= nil then print(type(last)) end
  n = n + 1
  return if n < 3 then n else nil end
end
local function each(iterator: function(): integer?)
  for _v in iterator do end
end
each(step)
```

```sh
cosmic hidden_parameter.tl # exits 4
```

```output
```

```teal file=hidden_parameter_kind.tl
local n = 0
local function step(_state?: string, last?: integer): integer?
  if last ~= nil then print(math.type(last)) end
  n = n + 1
  return if n < 3 then n else nil end
end
local function each(iterator: function(): integer?)
  for _v in iterator do end
end
each(step)
```

```sh
cosmic hidden_parameter_kind.tl
```

```output
integer
integer
```

### a coroutine is sent nothing

`coroutine.yield` is dynamically scoped, so what a coroutine yields and
returns is `any`. The declarations do not let a program send a value in.
A body with an optional parameter is a `function()`, so a sent value
would fill that parameter regardless of its type. A body reads the
locals around it.

```teal file=coroutine_sent.tl
local co = coroutine.create(function(first?: string)
  if first ~= nil then print(type(first)) end
end)
print(coroutine.resume(co, 5))
```

```sh
cosmic coroutine_sent.tl # exits 4
```

```output
```

```teal file=coroutine_unsent.tl
local first = "five"
local co = coroutine.create(function()
  print(type(first))
end)
print(coroutine.resume(co))
```

```sh
cosmic coroutine_unsent.tl
```

```output
string
true
```

### a fixed field is a view of a field that changes

An untyped record literal has a `mut` field wherever the program assigns
to that field. A test of a fixed field holds across a call. When the
field's type can be tested (a union, an optional or an enum), such a
record is not a subtype of one that declares the field fixed. Otherwise,
the call could write another member through the literal's own name.

```teal file=fixed_view.tl
local record Job
  note: string?
end

local function note(): string?
  return "by size"
end

local function read(job: Job, run: function()): string
  if job.note ~= nil then
    run()
    return job.note
  end
  return ""
end

local mine = { note = note() }
print(type(read(mine, function() mine.note = nil end)))
```

```sh
cosmic fixed_view.tl # exits 4
```

```output
```

### a function stored first in an untyped table reads itself

An empty literal takes its type from the first value stored in it. The
value is checked again with that type. So the function below, which
returns itself, is refused.

```teal file=first_store.tl
local made = {}
made.x = function(): string?
  return made["x"]
end
local read = made.x
if read ~= nil then print(type(read())) end
```

```sh
cosmic first_store.tl # exits 4
```

```output
```

```teal file=first_store_kind.tl
local made = {}
made.x = function(): string?
  return type(made["x"])
end
local read = made.x
if read ~= nil then print(read()) end
```

```sh
cosmic first_store_kind.tl
```

```output
function
```

### table.unpack spreads nil for a range outside the array

Each value returned by `table.unpack` with a range is a `T?`, except
when the checker can place the range within the array. So the array
below, unpacked from 0, is refused where `...: integer` is expected.

```teal file=unpack_range.tl
local function kinds(...: integer)
  local given = { ... }
  for i = 1, #given do
    local n: integer = given[i]
    print(type(n))
  end
end

kinds(table.unpack({ 7, 8, 9 }, 0, 3))
```

```sh
cosmic unpack_range.tl # exits 4
```

```output
```

```teal file=unpack_whole.tl
local function kinds(...: integer)
  local given = { ... }
  for i = 1, #given do
    local n: integer = given[i]
    print(type(n))
  end
end

kinds(table.unpack({ 7, 8, 9 }, 1))
```

```sh
cosmic unpack_whole.tl
```

```output
number
number
number
```

### next reads the named fields of a record with an array part

`next` is declared for a map alone. An array, and a record with an array
part, are refused. `ipairs` walks both.

```teal file=next_field.tl
local record Row is {string}
  size: integer
end

local row: Row = { "a", size = 5 }
local key, value = next(row, 1)
local index: integer? = key
local text: string? = value
print(type(index), type(text))
```

```sh
cosmic next_field.tl # exits 4
```

```output
```

```teal file=next_field_kind.tl
local record Row is {string}
  size: integer
end

local row: Row = { "a", size = 5 }
for index, text in ipairs(row) do
  print(type(index), type(text))
end
```

```sh
cosmic next_field_kind.tl
```

```output
number	string
```

### a comparator of table.sort that shortens the array is given nil

Lua takes the length of the list once and sorts in place, which would
pass nil to a comparator that removes elements. To prevent that,
`table.sort` sorts a copy and writes it back.

```teal file=sort_shrinks.tl
local xs: mut {integer} = { 4, 3, 2, 1 }
table.sort(xs, function(a: integer, b: integer): boolean
  if math.type(a) ~= "integer" then print(type(a), type(b)) end
  xs[#xs] = nil
  return a < b
end)
print(table.concat(xs, " "))
```

```sh
cosmic sort_shrinks.tl
```

```output
1 2 3 4
```

### gsub calls a function with fewer strings than it takes

For a pattern that is computed, each string after the first that
`string.gsub` passes to a function is a `string?`.

```teal file=gsub_captures.tl
local function swap(text: string, pattern: string): string
  local swapped = text:gsub(pattern, function(a: string, b: string): string
    return type(b) .. a
  end)
  return swapped
end

print(swap("a", "."))
```

```sh
cosmic gsub_captures.tl # exits 4
```

```output
```

```teal file=gsub_captures_kind.tl
local function swap(text: string, pattern: string): string
  local swapped = text:gsub(pattern, function(a: string, b: string?): string
    return type(b) .. a
  end)
  return swapped
end

print(swap("a", "."))
```

```sh
cosmic gsub_captures_kind.tl
```

```output
nila
```

### a loop gives its iterator values that are not checked

A `for` calls its iterator with the state and the last first value. Both
are held to the parameters. A state or a first control value that the
loop leaves out is nil, and is refused where the parameter takes no nil.

```teal file=iterator_values.tl
local function step(_state?: string, last?: string): integer?
  return if last == nil then 1 else nil end
end
for _v in step do end
```

```sh
cosmic iterator_values.tl # exits 4
```

```output
```

### a field of a module is read and never given

A record used as a value, such as a module, is a table that its module
fills with statements like `Limits.most = 8` or
`function Limits.of(...)`. Reading a declared field that no such
statement assigns is refused, because the field would be nil. Reading it
before the assignment runs is also refused. The assignment must be at
the module level, not inside a block or a function, which may not run.
For a record declared in a block or a function, any assignment counts,
and reads before it are not refused.

```teal file=static_field.tl
local record Limits
  most: integer
end

local most: integer = Limits.most
print(type(most))
```

```sh
cosmic static_field.tl # exits 4
```

```output
```

### the iterator of utf8.codes gives nil at the end

The iterator is declared to return two integers, or nil at the end.

```teal file=utf8_codes.tl
local step, text, start = utf8.codes("")
local at: integer = step(text, start)
print(type(at))
```

```sh
cosmic utf8_codes.tl # exits 4
```

```output
```

```teal file=utf8_codes_kind.tl
local step, text, start = utf8.codes("")
local at: integer? = step(text, start)
print(type(at))
```

```sh
cosmic utf8_codes_kind.tl
```

```output
nil
```

### math.floor and math.ceil return a float past the integers

Both return an integer, or raise where no integer equals the result.
Lua returns a float there.

```teal file=floor.tl
print(math.type(math.floor(1.5)), pcall(math.floor, 1e300))
```

```sh
cosmic floor.tl
```

```output
integer	false	bad argument #1 to 'math.floor' (number has no integer representation)
```

### the fields of a metatable are declared present

Each field of the record that `getmetatable` returns may be nil.

```teal file=metatable.tl
local meta = getmetatable("text")
if meta ~= nil then
  local name: string = meta.__name
  print(type(name))
end
```

```sh
cosmic metatable.tl # exits 4
```

```output
```

```teal file=metatable_kind.tl
local meta = getmetatable("text")
if meta ~= nil then
  local name: string? = meta.__name
  print(type(name))
end
```

```sh
cosmic metatable_kind.tl
```

```output
nil
```

[`doc/design.md`]: ../../design.md
[`doc/testing.md`]: ../../testing.md
[`lang/prelude.d.tl`]: ../../../lang/prelude.d.tl
[`lang/stdlib.d.tl`]: ../../../lang/stdlib.d.tl
