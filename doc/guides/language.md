# the language

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

This guide covers the rules of the Teal that cosmic reads, starting with
the cases a program meets first. Each section gives the rule, a program
that follows it, and the checker code that names the mistake.
`cosmic docs <code>` explains a code. `cosmic docs project` shows a
whole project.

## fields are fixed unless mut

A record field gets its value when you create the record. You cannot
assign to it afterward unless the record declares it `mut`. The checker
refuses an assignment to a fixed field with `field_fixed`
(`cosmic docs field_fixed`). To fix this, declare the field `mut` in the
record, or create a new record.

```teal
local record Counter
  name: string
  mut hits: integer
end

local counter: Counter = { name = "visits", hits = 0 }
counter.hits = counter.hits + 1
print(counter.name, counter.hits)
```

```output
visits	1
```

To create a record with a field changed, use a spread:
`{ ...r, field = v }`. The spread copies the fields that the record
declares, and the fields after it replace them. The source record does
not change. The copy is shallow, so a field that holds a record or an
array refers to the same value in both records.

```teal
local record Config
  host: string
  port: integer
  mut retries: integer
end

local base: Config = { host = "a", port = 80, retries = 3 }
local staging = { ...base, host = "b", port = 8080 }
print(staging.host, staging.port, staging.retries)
print(base.host, base.port)
```

```output
b	8080	3
a	80
```

The rules of the spread (`literal_spread`,
`cosmic docs literal_spread`):

- The spread must be the first item in the literal, and a literal can
  have only one spread.
- The source must be a value of a record or map type, not a table
  literal and not nilable. Test a `Config?` before spreading it. The checker refuses
  an array, a class value, or a record with an array part.
- The literal takes the source's record type, or the expected record
  type when the source is a value of that type. A source of another
  record type fails with `not_assignable`.
- The checker checks each field after the spread like any other record
  literal field. An unknown field fails with `literal_unknown`, and a
  value of the wrong type fails with `not_assignable`. A literal with a
  spread leaves out no field.
- The source evaluates once, before the field values after it. Those
  field values evaluate in the order written. Only declared fields of a
  record are copied.

A spread of a map copies all its entries to a new map. The items after
it replace entries or add new ones:

```teal
local keys: {string: string} = { ["Cmd+Z"] = "Undo", F1 = "Help" }
local mine: {string: string} = { ...keys, F1 = "Docs", F2 = "Put" }
print(mine["Cmd+Z"], mine["F1"], mine["F2"], keys["F1"])
```

```output
Undo	Docs	Put	Help
```

The parser refuses `readonly f: T` with `readonly_field`. Write `f: T`
instead.

## a keyword names a field

You can use any Lua reserved word as a field name in four places:

- after `.`
- as a key in a table literal
- as a field in a declaration
- as a function on a record (`function M.end()`)

Data from JSON or a protocol often has a field named `end`, `function`
or `not`. The compiler emits such a field as a string index
(`t["end"]`). A method call with a Lua keyword (`t:end()`) cannot be
emitted that way, so the parser refuses it (`reserved_method`). A class
method cannot use a Lua keyword as its name either.

The words cosmic adds to Lua (`continue`, `mut`, `is`, `as`, `asserts`,
`userdata`) act as keywords only in positions where a keyword is
expected. Anywhere else, each can name a variable, a parameter, a
function or a field as in Lua. No type can be named `mut`.

A line that starts with `is` or `as` followed by `=`, `,`, `.`, `:`, `[`
or `(` starts a statement, not an operator for the expression on the
previous line. A keyword after `.` or `:` is a field only on the same
line as the dot. On the next line, it starts a statement.

```teal
local record Span
  start: integer
  end: integer
end

local span: Span = { start = 2, end = 5 }
print(span.end - span.start)
```

```output
3
```

## narrowing

A test tells the checker what type a value has inside the branch it
guards. Inside `if job.note ~= nil`, `job.note` is a `string`. Both
fixed fields and locals narrow under `~= nil` and `is`. A comparison
with a string (`k == "abc"`) narrows a place that may hold strings, as
the next section shows. A comparison with a number narrows nothing.

```teal
local record Job
  name: string
  note: string?
end

local function describe(job: Job): string
  if job.note ~= nil then
    return job.name .. ": " .. job.note
  end
  return job.name
end

print(describe({ name = "sort", note = "by size" }))
print(describe({ name = "pack", note = nil }))
```

```output
sort: by size
pack
```

Two things stop narrowing. First, a `mut` field can change after the
test, so it never narrows. Copy it to a local and test the local.
Second, assigning a possibly nil value to a local drops the narrowing. A
later read that still relies on the narrowing fails with
`narrowing_dropped` (`cosmic docs narrowing_dropped`). Test the local
again after the assignment.

```teal
local record Slot
  mut note: string?
end

local function size(slot: Slot): integer
  local note = slot.note
  if note ~= nil then
    return #note
  end
  return 0
end

print(size({ note = "abc" }))
```

```output
3
```

A function cannot declare that it tests its argument (`v is T` as a
return type, `narrowing_return`). Write the test where you use the
result.

## a string is a type of its own

A string literal written as a type, such as `"circle"`, is the type of
that single string. A union of string literals, such as `"on" | "off"`,
lists the strings a value may hold, like an enum. Every value of a
literal type is a `string`.

An enum is the set of its strings. It is a subtype of any other enum or
union of literals that contains all of its strings. For example, `"a"`
is a subtype of `enum Kind "a" "b" end`, and `Kind` is a subtype of
`"a" | "b"`. A string outside the type fails with `enum_member`
(`cosmic docs enum_member`).

A field of a literal type can tag a union of records without declaring
an enum for each tag.

```teal
local record Circle
  kind: "circle"
  r: number
end

local record Square
  kind: "square"
  side: number
end

local type Shape = Circle | Square

local function area(s: Shape): number
  if s.kind == "circle" then
    return 3 * s.r * s.r
  end
  return s.side * s.side
end

print(area({ kind = "square", side = 2 }))
```

```output
4
```

`s is Circle` tests the tag too. When `s` is the union, it checks
`s.kind` against the strings of `Circle`'s tag and narrows the same way.
`is` takes only one type (`is_union`), so test each record separately.

When a record is the only table type in a union (`R | string`), `is`
checks `type(v) == "table"`. Records without a shared string-literal or
enum tag field can be told apart by field presence instead. Each member
needs a non-nil fixed field that no other member declares. For example,
in `Path | Calls` where only `Path` declares `path`, `g is Path` runs as
`g.path ~= nil`. A table literal matches the one member that declares
every field it names.

If neither a tag nor a unique field separates a record from the other
table types in a union, the checker refuses `is` (`is_on_record`). Add a
literal-type tag field or a unique fixed field to each record. A union
of two records that neither a tag nor a unique field separates fails
where you write the type (`untagged_union`).

Comparing a place against a string narrows it. Where `k == "a"` holds,
`k` has type `"a"`. Where it fails, an enum or a union of literals keeps
its remaining strings. A chain of tests covering every string of an enum
finishes the function, so the checker needs no `return` after it.
`k is "a"` narrows the same way. A local that the program assigns, or an
element or field of a table literal, widens back to the enum it was read
as, or to `string`, because the program may write another string there.

```teal
local enum Level
  "low"
  "high"
end

local function weight(level: Level): integer
  if level == "low" then
    return 1
  elseif level == "high" then
    return 10
  end
end

print(weight("high"))
```

```output
10
```

You can take a union apart the same way by testing its tag or its type
(`v is T`). Each branch sees the types that earlier tests leave. An
`else` branch catches all remaining types. Without an `else`, adding a
new member to the union later fails with `missing_return` at each `if`
that ends its function.

```teal
local record Circle
  kind: "circle"
  r: number
end

local record Square
  kind: "square"
  side: number
end

local function area(s: Circle | Square): number
  if s.kind == "circle" then
    return 3 * s.r * s.r
  elseif s.kind == "square" then
    return s.side * s.side
  end
end

local function describe(v: string | integer | boolean): string
  if v is string then
    return "text " .. v
  elseif v is integer then
    return "number " .. tostring(v + 1)
  else
    return "other"
  end
end

print(area({ kind = "circle", r = 1 }), describe(41), describe(true))
```

```output
3	number 42	other
```

## an array with named fields

A table with both an array part and named fields is a record that
declares both. `is {string}` declares the array part, and the body
declares the fields. Its literal mixes the two. `#r`, `r[1]`, `r.name`,
and a function field call like `r.run()` all work.

The checker refuses a map keyed by two types, `{string | integer: T}`,
with `key_type`. Declare a record instead. Use `{any: any}` for a table
whose shape is unknown, such as decoded data. Test for `{any: any}` with
`is`, and test each key and value you read from it. It is never `mut`.

```teal
local record Plugin is {string}
  name: string
  run: function(): string
end

local plugin: Plugin = { "a", "b", name = "demo", run = function(): string return "ran" end }
print(#plugin, plugin[1], plugin.name, plugin.run())
```

```output
2	a	demo	ran
```

The array part is a view, like `{T}`. Use `is mut {string}` to let the
program write its elements, like `mut {T}`. After the array part, the
record may name the one interface it implements:
`record Rows is {string}, Sized`.

```teal
local record Lines is mut {string}
  title: string
end

local lines: Lines = { title = "notes" }
lines[#lines + 1] = "first"
lines[#lines + 1] = "second"
print(lines.title, #lines, lines[2])
```

```output
notes	2	second
```

A call with a string in place of its arguments, `f "x"`, is not in the
grammar (`string_call`). Write `f("x")` instead.

## an enum of integers

`enum E: integer` declares named integers, such as wire-format values.
Each member has the form `NAME = n`, where `n` is an integer literal or
its negation. Write the minimum integer as `-0x8000000000000000`,
because Lua reads the decimal `9223372036854775808` as a float. The
declaration creates two things: the type `E` and the table `E` of its
members. `E.NAME` is a value of `E`. The checker refuses a misspelled
member where you write it (`field_unknown`) and suggests the nearest
name. A duplicate name or integer fails with `repeated_value`.

A value of `E` works wherever an `integer` is expected, including with
every operator. A plain `integer` is not a value of `E`, so a function
that takes an `E` requires a member. The enum table itself is not a
value of `E` (`declaration_value`).

```teal
local enum State: integer
  STOPPED = 0
  PLAYING = 1
  PAUSED = 2
end

local function label(s: State): string
  if s == State.PLAYING then
    return "playing"
  end
  return "not playing"
end

local wire: integer = State.PAUSED
print(label(State.PLAYING), wire, State.STOPPED + 1)
```

```output
playing	2	1
```

An integer from outside, such as a field a decoder reads off the wire,
becomes a member through the table's `of` function. `E.of(n)` returns
the member for `n`, or nil if `n` matches none, so the caller decides
what an unknown integer means. `E.name(v)` returns the name of a member.
No member is called `of` or `name` (`repeated_value`).

```teal
local enum State: integer
  STOPPED = 0
  PLAYING = 1
end

local function described(n: integer): string
  local s = State.of(n)
  if s == nil then
    return "unknown " .. tostring(n)
  end
  return State.name(s)
end

print(described(1), described(7))
```

```output
PLAYING	unknown 7
```

An integer enum declared inside a record is read through the record's
table, both in the same module and in any module that requires it. For
`enum State: integer` inside `record Messages`, write
`Messages.State.PLAYING`. An enum of strings (`enum E "a" "b" end`) has
no table, because its values are the strings themselves.

## choosing a module by name

`require(name)` with a computed name is refused (`computed_require`), so that the build sees every module a program
loads. To choose a module at run time, require each candidate by its literal name into a table keyed by name, and pick from
the table.

```teal
local Json = require("cosmic.json")
local Csv = require("cosmic.csv")

local counters: {string: function(string): integer} = {
  json = function(text: string): integer
    local list, _ = Json.decode_array(text)
    if list == nil then return 0 end
    return #list
  end,
  csv = function(text: string): integer
    local rows, _ = Csv.decode(text)
    if rows == nil then return 0 end
    return #rows
  end,
}

local count = assert(counters["json"])
print(count("[1, 2, 3]"))
```

```output
3
```

To run a file that a person may change while the program runs, such as a view or a rule, name its type and load it by its
path with [`cosmic.load`]: `Load.file_of("Parts.View")` loads files that return a `Parts.View`. The checker checks a file
each time that it changes.

## reading an array by index

`xs[i]` has type `T?`, because Lua returns nil for an out-of-range
index. With `xs[i] or 0`, an out-of-range read silently becomes 0. Four
ways to read an element handle the bounds explicitly
(`index_may_be_nil`, `cosmic docs index_may_be_nil`).

A loop `for i = 1, #xs do` counts the keys of `xs`, so in its body
`xs[i]` is a `T`. The same holds for a loop that counts down,
`for i = #xs, 1, -1 do`. A loop that never runs (`for i = 3, 1 do`, or a
step of 0), or runs only for a list of at most one item
(`for i = #xs, 1 do` with no step), fails with `loop_never_counts`. The
count holds when the loop runs between a literal of 1 or more and `#xs`
of a local `xs`, its step is a literal or omitted, and the body cannot
change `xs`. Where other code may also name `xs`, the body must follow
these rules:

- It calls only functions that run no program code. `assert` and `type`
  run none, whatever they are given. `print`, `tostring`, `tonumber`,
  `select`, `rawlen`, `string.*`, `math.*`, `utf8.*`, `table.concat`,
  `table.unpack` and a string's methods run none when given strings,
  numbers, booleans, enums, or arrays and maps of them. `ipairs`,
  `pairs` and `table.insert` run none when given an array or a map,
  whatever it holds. `table.insert` adds a key and removes none. A
  function or a class value may run code (a class's `__tostring` runs in
  `tostring`), so a call given one ends the count. Any other call also
  ends the count: a function the program declares, `table.remove`,
  `table.sort`, `pcall`, or a method of a record.
- It uses `<`, `<=`, `>` or `>=` only on numbers or strings, because a
  class's `__lt` may run in `a < b`.
- It loops with `for ... in` only over `ipairs` or `pairs` of an array
  or a map, and has no `<close>` local. It assigns neither `xs` nor `i`,
  and writes `xs` only at `xs[i]`. It writes nil to no table (any table
  may be `xs` under another name), and it gives each target of an
  assignment a value.

If nothing outside the function can name `xs`, the body may run any code
and loop over any iterator. This holds when `xs` is a local created from
a table literal, assigned nowhere else, read by no inner function, and
not yet stored, passed to a function, or given another name when the
loop ends. In that case, only a call given `xs` itself, such as
`table.remove(xs)`, ends the count.

If the body stops the loop from counting, the error at a read of `xs[i]`
names the earliest code in the body that may shorten `xs`, along with
its line.

A function made in the body may run later, when `xs` is shorter, so a
read inside one is still `T?`. `xs` is a name, not a field: `r.items` is
not counted, so copy it to a local. `ipairs` gives a `T` as well.

The loop also covers keys beside its index. In `for i = a, #xs - b do`
or `for i = #xs - b, a, -1 do` (with literal `a` and `b`), `xs[i - c]`
and `xs[i + c]` are a `T` for a literal `c` when the loop bounds keep
the key inside the array. For `xs[i - c]`, `a - c` must be 1 or more.
For `xs[i + c]`, `c` must be at most `b`. So `for i = 2, #xs - 1 do`
reads `xs[i - 1]`, `xs[i]` and `xs[i + 1]` as `T`.

```teal
local scores: mut {integer} = { 3, 1, 2 }
local total = 0
for i = 1, #scores do
  scores[i] = scores[i] * 2
  total = total + scores[i]
  print(tostring(i) .. ": " .. tostring(scores[i]))
end
print(total)
```

```output
1: 6
2: 2
3: 4
12
```

An index check narrows a single read: inside
`if i >= 1 and i <= #xs then`, `xs[i]` is a `T` for an integer local
`i`. The condition and the block follow the same rules as a loop body:
they call only functions that run no program code, shorten nothing, and
assign neither `xs` nor `i`.

A check that finds an element (`if xs[i] ~= nil then`) also allows
writing to `xs[i]`, until a call or removal that may shorten `xs`. This
holds when the element type does not include nil and no function made
before the check assigns `xs`. For example,
`xs[i], xs[j] = xs[j], xs[i]` swaps two tested elements.

```teal
local heights = { 1.0, 4.0, 1.0, 4.0 }
local function height(i: integer): number
  if i >= 1 and i <= #heights then
    return heights[i]
  end
  return 0.0
end
local smooth = 0.0
for i = 2, #heights - 1 do
  smooth = smooth + (heights[i - 1] + heights[i] + heights[i + 1]) / 3
end
print(smooth, height(9))
```

```output
5.0	0.0
```

When neither a loop nor an index check applies (such as a computed index
or a loop that calls a function), `Array.at(xs, i)` of [`cosmic.array`]
reads the element or raises an error with the index and the length. Use
`Array.at(xs, i)` when the caller has already bounded the index, so a
miss is a bug in the caller. A function whose caller may pass any index
returns `xs[i]` as `T?`, or returns `nil, why`.

```teal
local Array = require("cosmic.array")

local ranks = { 10, 20, 30 }
local middle = (#ranks + 1) // 2
print(Array.at(ranks, middle))
local ok, why = pcall(Array.at, ranks, 4)
print(ok, why)
```

```output
20
false	array: at(4) is outside the array of 3 (1 to 3)
```

`assert(xs[i])` also reads the element, but says less when it fails. For
a `{boolean}`, write `assert(xs[i] ~= nil)`. Do not write
`xs[i] or <default>`: it turns an out-of-range read into a wrong value.

## looping over a list

`for i, x in ipairs(list) do` gives `x` each value of a list `{T}`, in order, and `i` its index. `x` is a `T`, never nil.
Name the index `_` where the body does not read it. The loop reads the array part only, from index 1, and stops at the
first nil: a list with a hole is cut at the hole. For a map, write `for k, v in pairs(m) do`. A loop over the list
itself, `for x in list do`, is refused (`list_loop`), as Lua raises there; `cosmic fix` writes the `ipairs`. A map, a
record or an optional list after `in` is refused too (`not_callable`).

```teal
local names: {string} = { "ada", "grace", "edsger" }
for _, name in ipairs(names) do
  print(name:upper())
end
```

```output
ADA
GRACE
EDSGER
```

## integers and floats

`local t = 0` is an `integer`. A later `t = t + 1.5` is `number`, which is not an `integer`, so the checker refuses it
with `not_assignable` (`cosmic docs not_assignable`). Start an accumulator that will hold fractions as `0.0`, or write
`local t: number = 0`. A `number` becomes an integer only on purpose: `math.tointeger(n)` or `math.floor(n)`.

```teal
local total = 0.0
for _, price in ipairs({ 1.5, 2.25 }) do
  total = total + price
end
print(total)
print(math.floor(total))
```

```output
3.75
3
```

An integer has 64 bits. `+`, `-`, `*`, `//` and `math.abs` raise an error when the result needs more, where Lua gives a
wrong number in silence. A `for` loop may run to `math.maxinteger`. A hash or another algorithm that is defined to keep
the low 64 bits says so, with [`Number.wrapping_add`], [`Number.wrapping_sub`] or [`Number.wrapping_mul`] of [`cosmic.number`].
A hexadecimal literal of more than 64 bits, which Lua cuts in silence, is `hex_wraps`.
Compare before you compute where an input picks the number: `offset > size - length` instead of
`offset + length > size`.

```teal
local Number = require("cosmic.number")

local most = math.maxinteger
local ok, why = pcall(function(): integer return most + 1 end)
print(ok, tostring(why):match("attempt.*integer holds"))
print(Number.wrapping_add(most, 1) == math.mininteger)
```

```output
false	attempt to compute 9223372036854775807 + 1, which no integer holds
true
```

## operators that mix need parentheses

Lua has an order for all its operators, and few readers know the whole of it. C has another: `flags & 2 == 2` tests
`flags & 2` here and `2 == 2` there. So an expression that mixes operators shows its order with parentheses, or is refused
(`mixed_operators`, `cosmic docs mixed_operators`). `cosmic fix` writes the parentheses that Lua reads, so the meaning
stays. These orders need none:

- a comparison, a `not` or an `is` under `and` or `or`: `x ~= nil and not done`
- arithmetic or `..` in a comparison: `a + 1 < b`
- `*`, `/`, `//` and `%` under `+` and `-`, and `^` in other arithmetic: `a + b * c ^ 2`
- a chain of `+` and `-`, or of one of `*`, `..`, `and`, `or`, `&`, `|` and `~`: `a - b + c`
- a sign, `#` or `~` before one operand: `-a * b`, `#xs + 1`
- a `not` before an `is`, which is read first, or before another `not`: `not v is string`

So `(p and q) or r`, `(a * b) / c`, `-(a ^ b)` and `(not p) == q` are written with theirs. So is a chain of `/`, `//`,
`%`, `^`, `<<` or `>>`, where the grouping changes the result: `(a / b) / c`. A chunk of `cosmic -e` is held to none of
this.

```teal
local flags = 6
if (flags & 2) == 2 and flags + 1 > 3 then
  print((flags * 10) // 4)
end
```

```output
15
```

## a condition is asked once

A test that calls nothing returns the same result the second time. So a
condition written twice in one `if` chain, `and`, or `or` fails with
`condition_repeated`: `elseif a == 1` after `if a == 1`, `b and b`, or
`s == "a" or s == "a"`. Most often another test was meant. In an `and`,
only plain booleans are checked: `s and n and s` gives `s`. A `<` on a
class is treated as returning the same result, even though it runs the
class's `__lt`. A condition that calls a function may be written again,
and so may a condition with such a call between the two checks. An
`elseif` after branches that cover every possible value
(`elseif v == "c"` when `v` is `"a" | "b"` and both were tested) is also
`condition_repeated`. An `else` there is not.

## a line that begins with a parenthesis

Lua reads a `(` that begins a line as a call of the value before it: `local y = f` and then `(g or h)(1)` is one statement,
`local y = f(g or h)(1)`. The parser refuses it (`call_on_new_line`). End the statement before it with `;`, which
`cosmic fix` keeps there and deletes elsewhere.

## discarding a result on purpose

A result that may be a failure (`nil, why` or `false, why`) must be handled. Where the failure cannot matter, write
`local _, _ = call()`, one `_` for each value the call returns. `cosmic docs project` has the case and an example, in the
section "discarding a failure on purpose".

## the last expression is the value

An expression that is the last statement of a main chunk is its return
value. For example, `x + 1` on the last line returns the same value as
`return x + 1`. The expression must start with a name or a `(`. Write
`return` before a literal, a table, or a `-`.

This rule holds in `cosmic -e`, in an agent's snippet, and in a file.
Because a file is a module, what it returns must have a declaration: a
record, class, interface, or enum of the module, a function, or a local
declared with its type. The compiler refuses a bare `x + 1` or `p.items`
in a file (`export_not_declared`).

An expression anywhere else is not a statement, so the compiler refuses
it (`not_a_statement`). Only a call or an assignment can stand there. A
call on the last line is still a call.

## optionals are written T?

A value that may be nil has the type `T?`. For example, `string?` is a
string or nil. `T | nil` is refused. Write a map as `{string: string}`,
not `{string: string?}` (`array_of_optional`): a missing key already
reads nil, and assigning nil deletes it. Test the value or pass it to
`assert` before you use it, or the checker refuses it with
`nil_not_allowed` (`cosmic docs nil_not_allowed`).

You cannot use an optional that may hold a boolean (`boolean?`, an
element of `{boolean}`, or a decoded `Json.Value?`) as a condition or an
argument to `assert` (`condition_type`). Neither distinguishes nil from
false, so `assert(flags[1])` raises when the element is present and
false. Write what you mean instead: `x ~= nil` checks that the value is
present, and `x == true` checks that it is true.

Where either check holds, a name, a field, or an array element narrows
to non-nil. A read of a map stays optional, so name it first
(`local v = m[k]`). An optional of a type parameter (`T?`) is also
refused as a condition or an argument to `assert`, regardless of its
bounds, because `T` may be `boolean`. Test it with `x ~= nil`, or use
`must(x)`, which raises only on nil.

```teal
local function first_word(text: string): string?
  return text:match("%S+")
end

local word = first_word("hello world")
if word == nil then
  error("no words")
end
print(word)
```

```output
hello
```

## a type has an interface by having its fields

An interface names fields that values of many types share. A record,
class, or interface matches `Named` when it has each field `Named`
declares, with the exact same type. Each field must also be `mut` if the
interface field is `mut`, and omittable if the interface field is
omittable. A function field takes the value as its first parameter, so a
class provides it as a method. Two records or two classes with the same
fields stay distinct types. Only an interface is matched by its fields.

```teal
local interface Named
  name: string
end

local record Dog
  name: string
  legs: integer
end

local function greet(n: Named): string
  return "hello, " .. n.name
end

local d: Dog = { name = "rex", legs = 4 }
print(greet(d))
```

```output
hello, rex
```

Writing `is Named` after the type name is optional. It copies the
interface's fields into the type.

- A record inherits each field it omits, as the interface declares it,
  and a literal of the record must give that field a value.
- A class inherits each data field it omits, plus each function field
  that is `mut`, omittable, or does not take the interface as its first
  parameter. For every other function field, the class must define a
  method.

If the type declares a `mut` field, its type must match the interface's
field exactly. A fixed field is only read, so its type may be below the
interface's, such as `string` where the interface has `string?`. If a
class lacks a required method, the checker reports `interface_disagrees`
where the class is declared, not where a value is passed.

```teal
local interface Titled
  title: string
end

local record Page is Titled
  words: integer
end

local p: Page = { title = "intro", words = 120 }
print(p.title)
```

```output
intro
```

## a module extends another

`local record Win is Came` extends the module `Came`, which the file requires by that name. `Win` has the types, fields
and functions of `Came`. What `Win` declares itself replaces what `Came` has under the same name. The record stands at
the top level of its module, and neither it nor the record that `Came` returns has type parameters.

```teal file=words.tl
local Came = require("cosmic.string")

local record String is Came end

function String.words(text: string): {string}
  return String.split(String.trim(text), " ")
end

print(#String.words(" one two three "))
```

```sh
cosmic words.tl
```

```output
3
```

`String` starts as a copy of the table of `Came`. `Came` keeps its own functions, and they call each other and not those
of `String`. A later change to a `mut` field of one is not seen in the other. A type inside `Came` is one type under both
names. A value of type `String` is not a `Came`, so a function that takes a `Came` does not take it.

## a literal with no type is a record of its fields

A table literal of named items, with no type given where it is made, is a record of its own. It has a field for each
item, of the type of the item's value. A field is `mut` when the program assigns it through the local that holds the
literal, and fixed otherwise. The checker shows the record by its fields, `{ mut hits: integer, name: string }`. A field
the literal does not give is `field_unknown`, and the fix names the field to add or the type to declare.

```teal
local counter = { name = "visits", hits = 0 }
counter.hits = counter.hits + 1
print(counter.name, counter.hits)
```

```output
visits	1
```

The literal's record is below a declared record that has the same
fields:

- A fixed field of the declared record accepts a field with a type below
  its own, and an omittable field may be missing.
- A field that the program assigns cannot satisfy a fixed field when a
  test can tell its values apart (a union, an optional, an enum, an
  interface, or a record that holds one of those). Otherwise, the test
  would still hold after the field changes.
- A `mut` field of the declared record requires a `mut` field of the
  exact same type, present in the literal and assigned through its
  local, because a write through the declared record also changes the
  literal's record.
- A literal's field cannot satisfy an omittable `mut` field
  (`mut note?: string`), because a write may set it to nil. A `mut`
  field that the literal omits is not met either.

A class, a record with methods, or a record with an array part is not
matched by fields. Declare the type where you write the literal
(`local v: Config = { ... }`).

```teal
local record Point
  x: number
  y: number
end

local function norm(p: Point): number
  return math.sqrt(p.x * p.x + p.y * p.y)
end

local corner = { x = 3, y = 4 }
print(norm(corner))
```

```output
5.0
```

Two such records join to one with the fields of each: a field one of them lacks is optional (`{ x: integer, y: string? }`).
The record is also below a map that is not `mut`, `{string: V}`, when the value of each field is below `V`. Read that
way, a key the record lacks reads `nil`.

```teal
local colors = { red = 1, green = 2 }
local function total(m: {string: integer}): integer
  local sum = 0
  for _, v in pairs(m) do
    sum = sum + v
  end
  return sum
end
print(total(colors))
```

```output
3
```

A literal whose value is `nil` or of a type parameter cannot form a
record (`literal_needs_type`). Declare the type where you write the
literal.

The record made for a literal has only its own fields, so it fits a
recursive alias whose arms are maps of strings, such as [`Json.Value`].
You can pass `local warm = { id = "x", usage = { n = 1 } }` directly to
[`Json.encode`]. A declared record does not fit, because a value of it
may hold other fields.

A local that starts as nil (`local best = nil`) takes its type from the
first value stored in it. If `x` is an `integer`, `best = x` gives
`best` the type `integer?`. If a function reads the local before the
last store, or stores in it, declare the type:
`local best: integer? = nil`.

An empty literal with no type (`local rows = {}`, or among several
locals as in `local total, rows = 0, {}`) takes its type from the first
value stored in it. Writing `rows[#rows + 1] = row` or
`table.insert(rows, row)` makes an array of the row's type, and
`seen[name] = true` makes a map with keys of the type of `name`. Writing
a field first makes a map with string keys. The local's fields are then
string keys, so reading one may return nil:

```teal
local counts = {}
counts.ok = 1 -- counts is mut {string: integer}
counts.failed = (counts.failed or 0) + 1
```

Another name for the map reads it by key, as any map is read (`map_field`). A read of the local before any store, where
no array or map is wanted, is `literal_needs_type`. One that is never stored in nor read is left as it is, like any other local that is never read.

## a record type in braces

Two or more fields in braces write a record type where it is used:
`{x: number, y: number}`. Put `?` after a field's name when it may be
left out (`{n: integer, note?: string}`). One pair in braces is still a
map (`{string: integer}`), and its key is a type. With two or more
pairs, each key is a field name, even if it spells a type:
`{string: integer, number: integer}` is a record with the fields
`string` and `number`.

Two record types in braces with the same fields and types are the same
type, regardless of field order or module. A function that takes one
takes the other. One is below another when each of its fields is below
the other's and it has no extra fields. For example,
`{x: number, y: integer}` fits where `{x: number, y?: number}` is
expected.

A table literal is checked against it like a declared record, and a
literal with no type fits it by its fields. Its fields are fixed, so
declare a record with a `mut` field to assign one. A declared record is
its own type, distinct from braces with the same fields.

```teal
local function dist(a: {x: number, y: number}, b: {y: number, x: number}): number
  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

local origin: {x: number, y: number} = { x = 0, y = 0 }
local corner = { x = 3.0, y = 4.0 }
print(dist(origin, corner))
```

```output
5.0
```

A field in braces may not name a type parameter, since the braces are one type wherever they are written
(`shape_generic`): declare a generic record (`local record Pair<T> ... end`). A key that is a type, or a field named
twice, is `inline_record`.

## comparing and adding values of a type parameter

A type parameter ranges over every type, so a generic body cannot apply
`<` or `+` to its values (`generic_op`). A bound says which operators
the type supports.

- `T is Ordered` accepts a number type, a string type, or a class that
  declares `__lt` and `__le`. Two values of `T` compare with `<`, `<=`,
  `>` and `>=`.
- `N is Numeric` accepts `integer` or `number`. Two values of `N`
  support `+`, `-`, `*`, `%`, `//` and unary `-`, returning `N`, and
  compare with any number. `/` and `^` return `number`, as they do for
  integers.

A type whose values may be a number or a string, such as
`integer | string`, is not `Ordered`, because `1 < "a"` raises. An
integer enum is not `Numeric`, because the sum of two members need not
be a member. `Ordered`, `Numeric`, `Key` and `Some` are bounds only.
Declare a value as `T`, not `Ordered` (`bound_as_type`).

```teal
local function largest<T is Ordered>(xs: {T}, first: T): T
  local best = first
  for _, x in ipairs(xs) do
    if best < x then
      best = x
    end
  end
  return best
end

local function total<N is Numeric>(xs: {N}, zero: N): N
  local sum = zero
  for _, x in ipairs(xs) do
    sum = sum + x
  end
  return sum
end

print(largest({ 3, 9, 4 }, 0), largest({ "pear", "fig" }, ""))
print(total({ 1, 2, 3 }, 0), total({ 0.5, 0.25 }, 0.0))
```

```output
9	pear
6	0.75
```

A class orders its values with two methods: `__lt` for `<` and `>`, and
`__le` for `<=` and `>=`. Each takes the value and another of the class,
and returns a `boolean` (`metamethod_signature`). Two values of a class
compare with the operators whose methods the class declares. A class
that declares both is `Ordered`, so `table.sort` sorts an array of its
values with no comparator.

```text
local class Version
  major: integer
  minor: integer
  function __lt(self, other: Version): boolean
    return self.major < other.major or (self.major == other.major and self.minor < other.minor)
  end
  function __le(self, other: Version): boolean
    return not (other < self)
  end
end

local all: mut {Version} = { { major = 2, minor = 0 }, { major = 1, minor = 4 } }
table.sort(all) -- 1.4, then 2.0
```

## a class that releases what it holds

A class's method `__gc(self)` is its finalizer. Some time after the last
reference to a value is gone, Lua calls `__gc` once with the value alone
and drops what it returns. It suits a value that holds what the
collector cannot free itself, such as a child process or a descriptor.

A finalizer runs only where the program calls a Lua function or
`collectgarbage`, never between two statements with no call. The
checker's facts about a value's fields and an array's length hold across
a finalizer as they hold across any call. When release matters at a
known point, also bind the value to a `<close>` local. `__gc` is the
release when no one closed it.

```text
local class Lease
  id: integer
  function __gc(self)
    release(self.id)
  end
end
```

## closing what a block opened

A `<close>` local is closed when its block ends, whether by its last
line, a `return` or an error. Closing calls the value's `__close`
method. Lua closes nothing for nil, so an opener's failure would be
lost. For that reason, a `<close>` local whose value may be nil is
refused (`close_not_closable`).

Take the value with `!` or `assert`, which raise the failure:
`local child <close> = assert(Child.start(argv, opts))`. The same
pattern works for a [`Signal.guard`], a [`cosmic.net`] socket, an
[`Http.open`] response or a file opened by [`Fs.open_read`]. A file's
descriptor is its `fd`: `local f <close> = assert(Fs.open_read(path))`.
[`Fs.read`] reads a whole file without a `<close>` local. Where a
failure is not an error, test the value first:

```teal
local Fs = require("cosmic.fs")

local opened = Fs.open_read("notes.txt")
if opened ~= nil then
  local file <close> = opened
  print(file.fd)
end
```

A type of your own is closable too: declare it a class whose body has
`function __close(self)`, and make each value as a table literal.
[`Fs.Scratch`] is one. Without the method the compiler refuses `<close>`
(`close_not_closable`). Code that
only needs to run at the end of a block, and reads locals of the
function around it, is a [`cosmic.defer`]:
`local _ <close> = Defer.new(function() ... end)`.

## a method with type parameters of its own

A method of a class may take type parameters, written after its name as
on a function. Each call solves them from its arguments, and the class's
own type parameters stay in scope. A function written inline in the call
uses its declared return type even when its parameters are untyped. For
example, `map({ 1, 2 }, function(x): string return tostring(x) end)` has
type `{string}`. An interface's generic function field, such as
`get: function<T>(Store, Key<T>): T?`, is met by a generic method of the
same type.

```text
local class Bag
  items: {integer}

  function map<U>(self, f: function(integer): U): {U}
    local out: mut {U} = {}
    for i, item in ipairs(self.items) do
      out[i] = f(item)
    end
    return out
  end
end

local b: Bag = { items = { 1, 2 } }
local names = b:map(function(n: integer): string return "#" .. tostring(n) end) -- { "#1", "#2" }
```

## keying a map by a type parameter

A map is keyed by `integer`, `string`, `boolean`, an enum, or a record,
class, interface or userdata. A type parameter keys a map only when
bounded by `Key` or an interface. An unbounded `K` could be a `number`,
a union or a function, none of which can key a map (`key_type`).

A generic record that keys a map by its type parameter bounds that
parameter the same way. A type parameter passed to a bounded parameter
must carry that bound too (`bound_not_met`, `bound_unmet`). A
declaration may use the name `Key`, `Ordered`, `Numeric` or `Some`.
Where that declaration is in scope, the name refers to it.

```teal
local function index<K is Key, V>(xs: {V}, key: function(V): K): {K: V}
  local out: mut {K: V} = {}
  for _, x in ipairs(xs) do
    out[key(x)] = x
  end
  return out
end

local by_length = index({ "fig", "pear" }, function(s: string): integer return #s end)
print(by_length[3], by_length[4])
```

```output
fig	pear
```

## a generic type is related by how it uses each parameter

Two uses of one generic declaration, `Box<integer>` and `Box<number>`,
are related by how the body uses each type parameter. The checker infers
this from the fields, methods and listed interfaces, so you write
nothing extra.

- A parameter that is only read out (a non-`mut` field, a return, an
  element of `{T}`) is covariant: `Box<integer>` stands for
  `Box<number>`.
- A parameter that is only taken in (a parameter of a function field or
  method) is contravariant: `Sink<number>` stands for `Sink<integer>`,
  because it accepts every integer.
- A parameter that is both read and written (a `mut` field, a `mut {T}`,
  a map's key) is invariant: the type arguments must be the same type,
  and the error says so.
- A parameter that is not used is invariant, because a tag type
  (`Tagged<Meters>`) distinguishes values by that parameter alone.

The receiver of a class's method does not count as a use of the type
parameters, because a method is called on its own value. A function
field counts every parameter, including its first, because `b.f(other)`
may pass another value.

```teal
local record Box<T>
  value: T
end

local record Sink<T>
  put: function(T)
end

local ints: Box<integer> = { value = 2 }
local numbers: Box<number> = ints

local function feed(s: Sink<integer>)
  s.put(3)
end

feed({ put = function(n: number) print(n * 2) end })
print(numbers.value)
```

```output
6
2
```

## a schema is a type of handle

`local schema Name [[DDL]]` declares the tables a SQLite database holds.
`Name` is both a value and a class. As a value, you pass `Name` as
`schema` to [`Sqlite.open`] and [`Sqlite.memory`] in [`cosmic.sqlite`].
As a class, it is the type of the handle those functions return. A
`Name` handle works wherever a [`Sqlite.Handle`] is expected, but a
plain [`Sqlite.Handle`] is not a `Name`. The checker runs the DDL and
checks SQL sent to a `Name` handle against it, through parameters and
fields alike:

```teal
local Sqlite = require("cosmic.sqlite")

local schema Notes [[CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL) STRICT]]

local function body_of(db: Notes, id: integer): string
  local row = assert(db:one("SELECT body FROM notes WHERE id = ?1", { id }))
  return row:text(1)
end

local db = assert(Sqlite.memory({ schema = Notes }))
assert(db:run("INSERT INTO notes (body) VALUES (?1)", { "hi" }))
print(body_of(db, 1))
```

```output
hi
```

Only [`Sqlite.open`] and [`Sqlite.memory`] create a schema's handles.
Because a handle's metatable belongs to [`cosmic.sqlite`], the compiler
refuses a table literal of `Notes`, `v is Notes` and a function written
into `Notes` (`function Notes.f()`). The value `Notes` has the field
`ddl`.

A module exports a schema with `type Notes = Notes` in a record that
takes no type parameters. The record's table then holds the value too,
so another module opens a handle with `{ schema = Store.Notes }`. A
field typed [`Sqlite.Schema`] holds a schema with no known tables, which
opens a plain handle.

The DDL may also be written `local schema Name = <exp>`, where `<exp>`
joins parts with `..`. Each part is a string literal, a `<const>` local
in the same block holding a string literal, or the `ddl` of another
schema. That schema is a `local schema` declared above (`Notes.ddl`), or
one exported by a record (`store.Notes.ddl`). A schema with one piece
per table reads as their join, and a schema can extend the schema of
another module.

```teal
local NOTES <const> = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);"
local TAGS <const> = "CREATE TABLE tags (note INTEGER NOT NULL, tag TEXT NOT NULL);"
local schema Tagged = NOTES .. TAGS
local schema Dated = Tagged.ddl .. "CREATE TABLE dates (note INTEGER NOT NULL, at INTEGER NOT NULL);"

print(Dated.ddl == NOTES .. TAGS .. "CREATE TABLE dates (note INTEGER NOT NULL, at INTEGER NOT NULL);")
```

```output
true
```

## a value or a failure

A function that returns a value or a failure declares both lists of
results: `(T) | (nil, E)`. One position must tell the lists apart: it is
`true` in one list and `false` in the other, or `nil` in one and never
nil in the other. An optional, `any` or a type parameter with no bound
may be nil, and so may a union that holds one. So
`(integer?) | (nil, string)` is refused (`lists_overlap`): a `nil` first
value would not say which list the call returned.

A type parameter with a bound is never nil, since no bound holds `nil`.
`T is Some` says only that: it takes every type that is never nil, and
gives the body nothing more. So a counted loop and a length test show an
element of a `{T}`. A generic function returns `(T) | (nil, E)` with
`T is Some`, and `(T | false) | (nil, E)` where "none" is a value. A
type that may be nil, or a type parameter with no bound, does not meet
`Some` (`bound_unmet`).

A test against `false` drops `false` where it fails: after
`if v == false then return end`, a `T | false` is a `T`. That is how a
caller tells "none" apart from a value of a type parameter, which has no
tag for `is`.

```teal
local function first<T is Some>(xs: {T}): (T) | (nil, string)
  local x = xs[1]
  if x == nil then
    return nil, "empty"
  end
  return x
end

local n, _ = first({ 3, 4 })
local s, _ = first({ "fig" })
local empty: {integer} = {}
local none, why = first(empty)
print(n, s, none, why)
```

```output
3	fig	nil	empty
```

The caller binds the results to locals and tests one, most often the
value. The test narrows the other locals. Where the value is nil, the
failure is an `E`. Where the value is not nil, the failure is nil.
Testing any of the locals with `if v`, `v == nil`, `v == true` or
`v == false` rules out the lists that could not produce that value. A
test on another local after it rules out more. Assigning to one of the
locals ends this narrowing. Assigning another such call to all of them,
in the same order (`n, why = first(more)`), begins it again.

- `if n then` tells the lists apart only where the value is never
  `false`. Where it may be `false` (a `boolean`), test `n ~= nil`.
- `assert(f())` works when exactly one list has a first value that is
  never nil or false, and every other list's first value is nil or
  false. It then returns that list's values and raises the failure from
  the other lists. Any other shape is refused (`alternatives_as_value`).
  Where the value may be `false` (`(boolean) | (nil, E)`), test it
  against `nil`.
- Some contexts keep only the first return value: a single local
  (`local text = f()`), an operand, or an argument before the last. In
  those contexts, a call whose lists are told apart by a nil first value
  returns that value as an optional and drops the failure. For example,
  `local text = Fs.read(path)` has type `string?`, and
  `assert(f(), "message")` passes the value. A call whose lists are told
  apart by `false`, such as `pcall`, has no single value
  (`alternatives_as_value`).
- A call that may return a failure cannot be a statement on its own
  (`failure_ignored`). Neither can `local _ = f()`, because one unused
  name drops the failure too. Bind its results, or discard them on
  purpose with `local _, _ = f()`.
- A library call that only computes a value cannot be a statement on its
  own either: `s:upper()` changes nothing (`value_unused`). Write
  `local _ = s:rep(n)` when the call is meant to raise.
- A call in the last argument position passes on whichever list it
  returns when every parameter it fills is `any`. For example,
  `print(f())` prints the value, or `nil` and the failure. `pcall(f)`
  returns `true` before each of the lists of `f`, or `false` and the
  error.

```teal
local function parse(s: string): (integer) | (nil, string)
  local n = math.tointeger(tonumber(s))
  if n == nil then
    return nil, "not a number: " .. s
  end
  return n
end

local n, why = parse("12")
if n == nil then
  print(why:upper())
else
  print(n + 1)
end

local value, reason = parse("x")
if value == nil then
  print(reason)
else
  print(value * 2)
end
```

```output
13
not a number: x
```

Where `E` is a `string`, the failure is only words. A
[`cosmic.failure`] keeps three things apart: what went wrong
(`message`), the path it concerns (`path`), and the errno that says why
(`errno`, 0 where no system call failed). So a caller tests the cause,
not the words. A failure is not a string. `tostring` gives its text,
`path: message`, and so do `print` and an uncaught `error` or `assert`.
Where a string is wanted, the checker's fix suggests
`tostring(why)`.

```teal
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

local function open(path: string): (integer) | (nil, Failure)
  local fd, _, errno = sys.open(path, sys.O_RDONLY)
  if fd == nil then
    return nil, Failure.system(errno, path)
  end
  return fd
end

local fd, why = open("/no/such/file")
if fd == nil then
  print(why.errno == sys.ENOENT, tostring(why))
end
```

```output
true	/no/such/file: No such file or directory
```

[`cosmic.array`]: ../../cosmic/array.tl
[`cosmic.defer`]: ../../cosmic/defer.tl
[`cosmic.failure`]: ../../cosmic/failure.tl
[`cosmic.load`]: ../../cosmic/load.tl
[`cosmic.net`]: ../../cosmic/net.tl
[`cosmic.number`]: ../../cosmic/number.tl
[`cosmic.sqlite`]: ../../cosmic/sqlite.tl
[`Fs.open_read`]: ../../cosmic/fs.tl
[`Fs.read`]: ../../cosmic/fs.tl
[`Fs.Scratch`]: ../../cosmic/fs.tl
[`Http.open`]: ../../cosmic/http/init.tl
[`Json.encode`]: ../../cosmic/json.tl
[`Json.Value`]: ../../cosmic/json.tl
[`Number.wrapping_add`]: ../../cosmic/number.tl
[`Number.wrapping_mul`]: ../../cosmic/number.tl
[`Number.wrapping_sub`]: ../../cosmic/number.tl
[`Signal.guard`]: ../../cosmic/signal.tl
[`Sqlite.Handle`]: ../../cosmic/sqlite.tl
[`Sqlite.memory`]: ../../cosmic/sqlite.tl
[`Sqlite.open`]: ../../cosmic/sqlite.tl
[`Sqlite.Schema`]: ../../cosmic/sqlite.tl
