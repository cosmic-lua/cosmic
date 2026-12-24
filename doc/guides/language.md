# the language

The rules of the Teal that cosmic reads, in the cases a program meets first. Each section gives the rule, a
program that follows it, and the checker code that names the mistake. `cosmic docs <code>` explains a code; `cosmic docs
project` shows a whole project.

## fields are fixed unless mut

A record's field is given its value where the record is made. It is not assigned afterward, unless the record declares it
`mut`. Assigning a fixed field is refused with `field_fixed` (`cosmic docs field_fixed`). The fix is `mut` in the
record, or a new record.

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

A record with one field changed is made with a spread, `{ ...r, field = v }`. The spread copies the fields that the
record declares, and the fields written after it replace them. The source is not changed. The copy is shallow: a field
that holds a record or an array holds the same one in both.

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

The rules of the spread (`literal_spread`, `cosmic docs literal_spread`):

- It is the first item of the literal, and the only one.
- Its source is a value of a record type, not a table literal and not nilable: test a `Config?` before spreading it. An array, a map, a class
  value and a value of a record with an array part are refused.
- The literal is a value of the record the source is, or of the record the literal is wanted as, when the source is a
  value of it. A source of another record type is `not_assignable`.
- Each field after it is checked as a field of a literal of the record is: an unknown field is `literal_unknown`, a value
  of the wrong type `not_assignable`. A literal with a spread leaves out no field.
- The source is evaluated once, before the values after it, which are evaluated in the order written. Only the declared
  fields are copied.

`readonly f: T` is a form of the old grammar. The parser refuses it (`readonly_field`): write `f: T`.

## a keyword names a field

Every word Lua reserves names a field: after `.`, as a key of a table literal, as a field of a declaration, and as a
function of a record (`function M.end()`). Data from JSON or a protocol often has a field named `end`, `function` or `not`.
The Lua that the compiler makes writes such a field as a string index (`t["end"]`). A method call of a Lua keyword
(`t:end()`) cannot be written that way, so the parser refuses it (`reserved_method`), and a method of a class
cannot have one as its name. The words cosmic adds to those of Lua (`continue`, `mut`, `is`, `as`, `asserts`,
`userdata`) are read as keywords only where one stands, so each names a variable, a parameter, a function or a field as in Lua. No
type is named `mut`. A line that begins `is` or `as` and goes on with `=`, `,`, `.`, `:`, `[` or `(` begins a statement,
and is no operator of the expression on the line before.
A keyword after `.` or `:` is a field only on the line of the dot: on the next line it
begins a statement.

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

A test tells the checker what a value is, inside the branch it guards. After `if job.note ~= nil`, `job.note` is a `string`
there. A fixed field narrows, and so does a local, whether the test is `~= nil` or `is`. A comparison with a string
(`k == "abc"`) narrows a place that may hold strings, as the next section shows. A comparison with a number narrows nothing.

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

Two things stop a narrowing. A `mut` field can change under the test, so it narrows nothing: copy it to a local and test
the local. Assigning the local a value that may itself be nil drops what the test showed, and `narrowing_dropped`
(`cosmic docs narrowing_dropped`) names the read that still needs it: test the value again after the assignment.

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

A function that tells its callers what an argument is declares it, as `v is string`, and its body returns a test of that
argument and nothing else. A body that does not show it is refused with `narrows_unproved` (`cosmic docs narrows_unproved`).

```teal
local function is_text(v: string | integer): v is string
  return v is string
end

local value: string | integer = "abc"
if is_text(value) then
  print(#value)
end
```

```output
3
```

## a string is a type of its own

A string literal written as a type, `"circle"`, is the type of that one string. A union of them, `"on" | "off"`, is the
strings a value may be, as an enum is. A value of a literal type is a `string`. An enum is the set of its strings: it is
below another enum, or a union of literals, that holds each of them, so `"a"` is below `enum Kind "a" "b" end`, and
`Kind` is below `"a" | "b"`. A string that the type does not hold is `enum_member` (`cosmic docs enum_member`).

A field of a literal type tags a union of records, with no enum for each tag.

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

`s is Circle` tests the tag too: where `s` is the union, it runs as a test of `s.kind` against the strings of
`Circle`'s tag, and narrows alike. `is` takes one type (`is_union`): test each record apart. A record that is
the one table a value may be (`R | string`) is told by `type(v) == "table"`. Records with no field that every one types
by a string literal or an enum may be told apart by being there instead: each requires a fixed field, never nil, that no other member
declares. `g is Path` in `Path | Calls`, where only `Path` declares `path`, runs as `g.path ~= nil`, and a literal is
the one member that declares every field it names. Where neither tells a record from the other tables a value may be,
`is` is refused (`is_on_record`), and the fix is a tag field of a literal type in each record, or a field of its own.
A union of two records that neither a tag nor a field of its own tells apart is refused already where its type is
written (`untagged_union`).

A test of a place against a string narrows it. Where `k == "a"` holds, `k` is `"a"`. Where it fails, an enum or a union
of literals keeps its other strings, so a chain of tests over every string of an enum ends the function, and the
checker needs no `return` after it. `k is "a"` narrows alike. A local the program assigns, and an element or field of
a table literal, takes back the enum the value was read as, or `string`, since the program may write another string there.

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

A union is taken apart the same way, by a test of its tag or of its type (`v is T`): each branch sees what the tests
before it leave. An `else` takes all the rest. With no `else`, a member added to the union later is refused at each such
`if` that ends its function (`missing_return`).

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

A table that holds an array part and named fields is a record that declares both: `is {string}` makes the array part, and
the body declares the fields. Its literal mixes the two, and `#r`, `r[1]`, `r.name` and a call of a function field, `r.run()`, all work. A map keyed by two
types, `{string | integer: T}`, is refused on purpose (`key_type`): declare the record instead.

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

The array part is a view, as `{T}` is: `is mut {string}` lets the program write its elements, as a `mut {T}` is
written. After the array part, the record may name the one interface it implements: `record Rows is {string}, Sized`.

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

A call with a string in place of its arguments, `f "x"`, is not in the grammar (`string_call`): write `f("x")`.

## an enum of integers

`enum E: integer` declares named integers, such as the values of a wire format. Each member is `NAME = n`, `n` an integer
literal or its negation; the least integer is written `-0x8000000000000000`, since Lua reads the decimal
`9223372036854775808` as a float. The declaration gives two things: the type `E`, and the table `E` of its members. `E.NAME` is a
value of `E`. A misspelled member is refused where it is written (`field_unknown`), with the nearest name. A name or an
integer written twice is refused (`repeated_value`).

A value of `E` is an `integer` wherever one is wanted, and every operator takes it as one. An integer is not a value of
`E`, so a function that takes an `E` gets a member. The enum's table is not a value of `E` (`declaration_value`).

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

An integer that comes from outside, such as a field a decoder read off the wire, becomes a member through the table's
function `of`: `E.of(n)` returns the member `n` is, or nil where it is none, so the caller decides what an unknown integer
means. `E.name(v)` returns the name of a member. No member is called `of` or `name` (`repeated_value`).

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

An integer enum declared inside a record is read through the record's table, here and in a module that requires it:
`Messages.State.PLAYING` for `enum State: integer` inside `record Messages`. An enum of strings (`enum E "a" "b" end`)
has no table, since its values are the strings themselves.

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


## reading an array by index

`xs[i]` is `T?`: Lua gives nil for an index out of range. Write `xs[i] or 0` and an out-of-range read becomes a zero that
nothing reports. Four ways to read that name the case instead (`index_may_be_nil`, `cosmic docs index_may_be_nil`).

A loop `for i = 1, #xs do` counts the keys of `xs`, and in its body `xs[i]` is a `T`. So does a loop that
counts down, `for i = #xs, 1, -1 do`. A loop that never counts as it is written (`for i =
3, 1 do`, a step of 0), or only for a list of at most one item (`for i = #xs, 1 do` with no step), is `loop_never_counts`. A read holds when the loop runs between a literal of 1 or more and `#xs` of a local
`xs`, its step is a literal or left out, and the body cannot change `xs`. Where other code may name `xs`, that last means:

- It calls only functions that run no code of the program. `assert` and `type` run none, whatever they are given.
  `print`, `tostring`, `tonumber`, `select`, `rawlen`, `string.*`, `math.*`, `utf8.*`, `table.concat`,
  `table.unpack` and a string's methods run none when given strings, numbers, booleans, enums or arrays and maps of
  them. `ipairs`, `pairs` and `table.insert` run none when given an array or a map, whatever it holds: `table.insert`
  adds a key and takes none out. A function or a class value may run code (a class's `__tostring` runs in
  `tostring`), so a call given one ends it. So does any other call: a function the program declares,
  `table.remove`, `table.sort`, `pcall`, or a method of a record.
- It compares with `<`, `<=`, `>` or `>=` only numbers or strings: a class's `__lt` may run in `a < b`.
- It loops with `for ... in` only over `ipairs` or `pairs` of an array or a map, and has no `<close>` local. It
  assigns neither `xs` nor `i`, writes `xs` only at `xs[i]`, writes nil to no table (any table may be `xs` under
  another name), and gives each target of an assignment a value.

The body may run any code, and loop over any iterator, where nothing but the function's own code can name `xs`: a local
made with a table literal, assigned nowhere else, read by no function made inside, and not yet stored, passed to a function
or given another name when the loop ends. Then only a call given `xs` itself, such as `table.remove(xs)`, ends the count.

Where the body stops the loop from counting, the error at a read of `xs[i]` names the earliest code in the body that may
shorten `xs`, and its line.

A function made in the body may run later, when `xs` is shorter, so a read inside one is still `T?`. `xs` is a name,
not a field: `r.items` is not counted, so copy it to a local. `ipairs` gives a `T` as well.

The loop holds the keys beside its index too. In `for i = a, #xs - b do` or `for i = #xs - b, a, -1 do`, with `a` and `b` literals, `xs[i - c]` and
`xs[i + c]` are a `T` for a literal `c` where the bounds of the loop keep the key inside the array: for `xs[i - c]`, `a - c`
is 1 or more; for `xs[i + c]`, `c` is at most `b`. So `for i = 2, #xs - 1 do` reads `xs[i - 1]`, `xs[i]` and `xs[i + 1]`.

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

A test of the index says it for one read: in the block of `if i >= 1 and i <= #xs then`, `xs[i]` is a `T` for an integer
local `i`. The condition and the block are held to the rule of the loop's body: they call only functions that run no
code of the program, shorten nothing, and assign neither `xs` nor `i`.

A test that finds an element (`if xs[i] ~= nil then`) says that `xs[i]` may be written too, until a call or a removal that
may shorten `xs`, where the elements have no nil in their type and no function made before the test assigns `xs`: `xs[i], xs[j] = xs[j], xs[i]` swaps two elements that were tested.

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

Where neither can say it (an index worked out, a loop that calls a function), `Array.at(xs, i)` of [`cosmic.array`] reads
the element or raises with the index and the length. It is for an index the caller has already bounded, so a miss is a bug
in the caller; a function whose caller may pass any index returns `xs[i]` as the `T?` it is, or `nil, why`.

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

`assert(xs[i])` reads it too, and says less when it fails (of a `{boolean}`, write `assert(xs[i] ~= nil)`). Do not write `xs[i] or <default>`: it turns an out-of-range read
into a wrong value.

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

A test that calls nothing answers the same the second time. So a condition written twice in one `if` chain, `and` or `or` is
`condition_repeated`: `elseif a == 1` after `if a == 1`, `b and b`, `s == "a" or s == "a"`. Most often another test was
meant. In an `and`, only plain booleans are judged: `s and n and s` gives `s`. A `<` of a class is taken to answer the
same, though it runs the `__lt` of the class. A condition that calls a function may be written again, and so may one with such a call between. An
`elseif` after branches that take every value there is (`elseif v == "c"` where `v` is `"a" | "b"` and both were tested) is
`condition_repeated` too; an `else` there is not.

## a line that begins with a parenthesis

Lua reads a `(` that begins a line as a call of the value before it: `local y = f` and then `(g or h)(1)` is one statement,
`local y = f(g or h)(1)`. The parser refuses it (`call_on_new_line`). End the statement before it with `;`, which
`cosmic fix` keeps there and deletes elsewhere.

## discarding a result on purpose

A result that may be a failure (`nil, why` or `false, why`) must be handled. Where the failure cannot matter, write
`local _, _ = call()`, one `_` for each value the call returns. `cosmic docs project` has the case and an example, in the
section "discarding a failure on purpose".

## the last expression is the value

An expression that is the last statement of a main chunk is its value, as if `return` stood before it: `x + 1` on the
last line returns what `return x + 1` would. It starts with a name or a `(`: write `return` before a literal, a table or
a `-`. This holds in `cosmic -e`, in an agent's snippet and in a file. But a file is a module, so what it returns must
have a declaration: a record, class, interface or enum of the module, a function, or a local declared with its type. A
bare `x + 1` or `p.items` is refused there (`export_not_declared`). An expression anywhere else is not a statement and
the compiler refuses it (`not_a_statement`): only a call or an assignment may stand there. A call on the last line is a
call as before.

## optionals are written T?

A value that may be nil has the type `T?`: `string?` is a string or nil. `T | nil` is the old spelling and is refused. A
map holds `{string: string}`, not `{string: string?}`: a missing key already reads nil, and assigning nil deletes it
(`array_of_optional`). Use the value only after a test or `assert`, or the checker refuses it with `nil_not_allowed`
(`cosmic docs nil_not_allowed`).

An optional that may hold a boolean (`boolean?`, an element of a `{boolean}`, a decoded `Json.Value?`) is no condition
and no argument of `assert`: nil and false would not be told apart, and `assert(flags[1])` raises where the element is
there and false (`condition_type`). Write which is meant: `x ~= nil` says the value is there, `x == true` that it is
true. Either leaves a name, a field or an element of an array not nil where it holds; a read of a map stays optional, so
name it first (`local v = m[k]`). An optional of a type parameter (`T?`) is held the same way, whatever the parameter's
bounds, since `T` may stand for `boolean`: test it with `x ~= nil`, or take it with `must(x)`, which raises at nil alone.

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

An interface names fields that values of many types share. A record, class or interface is a `Named` when it has
each field `Named` declares, of exactly that type, `mut` where the interface's is and omittable where the interface's
is. A function field takes the value as its first parameter, so a class has it as a method. Two records, or two
classes, with the same fields stay two types: only an interface is met by fields.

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

Writing `is Named` after the name is optional. It brings the interface's fields in: a record has each field it leaves
out, as the interface declares it, and a literal of the record gives the field a value. A class has each data field it
leaves out, and each function field that is `mut` or omittable or whose first parameter is not the interface itself,
but writes a method for each other function field. A field the type does declare must be the interface's
exactly, and a method a class lacks is reported where the class is declared (`interface_disagrees`), not where a value
is passed.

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

The record is below a declared record that has the same fields: a fixed field of the declared record takes a field of a
type below its own, and a field it may leave out may be missing. A field that the program assigns is no fixed field
where a test may tell its values apart (a union, an optional, an enum, an interface, or a record that holds one of those), since
the test would hold after the field changes. A `mut` field of the declared record needs a `mut` field
of exactly its type, given in the literal and assigned through its local, since a write through the declared record
changes the literal's record too. So a `mut` field the declared record may leave out (`mut note?: string`), which a
write may set to nil, is not met by a literal's field, and neither is one the literal lacks.
A class, a record with methods, or a record with an array part is not met by fields: write the literal against it where
it is made (`local v: Config = { ... }`).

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

A literal whose value is `nil` or of a type parameter has no record to make, and is `literal_needs_type`: declare the
type where the literal is made.

The record made for a literal has its fields and no others, so it is also a value of a recursive alias whose arms
are maps of strings, such as [`Json.Value`]: `local warm = { id = "x", usage = { n = 1 } }` is passed to [`Json.encode`]
as it is. A declared record is not, since a value of it may hold other fields.

A local that starts as nil (`local best = nil`) takes its type from the first value stored in it: `best = x`, where `x` is an
`integer`, makes it an `integer?`. Where a function reads it before the last store, or stores in it, declare it: `local best:
integer? = nil`.

An empty literal with no type (`local rows = {}`, or one of several locals: `local total, rows = 0, {}`) takes its
type from the first thing stored in it: `rows[#rows + 1] = row` or `table.insert(rows, row)` makes an array of the
row, and `seen[name] = true` a map of the key. A field written first makes a map of string. The local's fields are
then the keys of their names, and a read of one may be nil:

```teal
local counts = {}
counts.ok = 1 -- counts is mut {string: integer}
counts.failed = (counts.failed or 0) + 1
```

Another name for the map reads it by key, as any map is read (`map_field`). A read of the local before any store, where
no array or map is wanted, is `literal_needs_type`. One that is never stored in nor read is left as it is, like any other local that is never read.

## a record type in braces

Two or more fields in braces write a record type where it is used: `{x: number, y: number}`. A field may be left out
where `?` follows its name (`{n: integer, note?: string}`). One pair in braces is still a map, `{string: integer}`,
and its key is a type. With two or more pairs each key is a field name, even one that spells a type:
`{string: integer, number: integer}` is a record with the fields `string` and `number`. Two record types in braces with
the same fields and types are one type, in any order of the fields and in any module, so a module's function that takes
one takes the other. One is below another where each of its fields is below the other's and it has no field more:
`{x: number, y: integer}` is passed where `{x: number, y?: number}` is wanted. A table literal is held to it as to a
declared record, and a literal with no type fits it by its fields. Its fields are fixed: declare a record with a `mut`
field to assign one. A declared record is a type of its own, which the braces with its fields are not.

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

A type parameter ranges over every type, so a generic body may not apply `<` or `+` to its values (`generic_op`). A
bound says which operators it takes. `T is Ordered` takes a number type, a string type, or a class that declares
`__lt` and `__le`: two values of `T` compare with `<`, `<=`, `>` and `>=`. `N is Numeric` takes `integer` or `number`:
two values of `N` take `+`, `-`, `*`, `%`, `//` and unary `-`, which return `N`, and compare with any number. `/`
and `^` return `number`, as they do for integers.

A type whose values may be a number or a string, such as `integer | string`, is no `Ordered`, because `1 < "a"` raises.
An integer enum is no `Numeric`, because the sum of two members need not be a member. `Ordered`, `Numeric`, `Key` and
`Some` are bounds only: a value is declared `T`, not `Ordered` (`bound_as_type`).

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

A class orders its values with the methods `__lt`, which `<` and `>` call, and `__le`, which `<=` and `>=` call. Each
takes the value and another of the class and returns a `boolean` (`metamethod_signature`). Two values of a class compare
with the operators whose methods it declares, and a class that declares both is `Ordered`, so `table.sort` of an array
of its values needs no comparator.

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

A class's method `__gc(self)` is its finalizer: Lua calls it once, some time after the last reference to a value is
gone, with the value alone, and drops what it returns. It suits a value that holds what the collector cannot free
itself, such as a child process or a descriptor. A finalizer runs only where the program calls a Lua function or
`collectgarbage`, never between two statements with no call, so the checker's facts about a value's fields and an
array's length hold across it as they hold across any call. A value whose release matters at a known point should
also be a `<close>` local; `__gc` is the release when no one closed it.

```text
local class Lease
  id: integer
  function __gc(self)
    release(self.id)
  end
end
```

## closing what a block opened

A `<close>` local is closed when its block ends, however it ends: by its
last line, a `return` or an error. Closing calls its type's `__close`.
Lua closes nothing for nil, so an opener's failure would be lost, and a
`<close>` local whose value may be nil is refused (`close_not_closable`).
Take the value with `!` or `assert`, which raise the failure:
`local child <close> = assert(Child.start(argv, opts))`. The same line holds a
[`Signal.guard`], a [`cosmic.net`] socket, an [`Http.open`] response or
a file [`Fs.open_read`] opened, whose descriptor is its `fd`:
`local f <close> = assert(Fs.open_read(path))`. [`Fs.read`] reads a whole
file without one. Where a failure is no error, test the value first:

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

A method of a class may take type parameters, written after its name as a function's are. Each call solves them from
its arguments, and a class's own parameters stay in scope. A function written in the call gives what its return list
says, also where it leaves its own parameters untyped: `map({ 1, 2 }, function(x): string return tostring(x) end)` is a
`{string}`. An interface's generic function field, such as
`get: function<T>(Store, Key<T>): T?`, is met by a generic method of the same type.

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

A map is keyed by `integer`, `string`, `boolean`, an enum, or a record, class, interface or userdata. A type parameter
keys a map only where `Key` bounds it, or an interface does: an unbounded `K` may be `number`, a union or a function,
which no key is (`key_type`). A generic record that keys a map by its parameter bounds it the same way, and a type
parameter passed on to a bounded one is bounded by it too (`bound_not_met`, `bound_unmet`). A declaration may take the
name `Key`, `Ordered`, `Numeric` or `Some`; where it is in scope, the name is the declaration's.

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

## several bounds

A type parameter may have several bounds, written `T is A & B`. A type argument meets each of them, and the body
takes what each gives: the fields of each interface, `<` from `Ordered`, a map key from `Key`. The bounds are a set,
so `A & B` and `B & A` are one type. Where a type parameter is passed on to one bounded by more, the fix names the
bounds to write.

```teal
local function unique_sorted<T is Ordered & Key>(xs: {T}): {T}
  local seen: mut {T: boolean} = {}
  local out: mut {T} = {}
  for _, x in ipairs(xs) do
    if seen[x] ~= true then
      seen[x] = true
      out[#out + 1] = x
    end
  end
  table.sort(out)
  return out
end

print(table.concat(unique_sorted({ "pear", "fig", "pear" }), " "))
```

```output
fig pear
```

## a generic type is related by how it uses each parameter

Two uses of one generic declaration, `Box<integer>` and `Box<number>`, are related by how the body uses each type
parameter. The checker reads it from the fields, methods and listed interfaces, so nothing is written for it.

- A parameter that is only read out (a field that is not `mut`, a return, an element of `{T}`) is covariant:
  `Box<integer>` stands for `Box<number>`.
- A parameter that is only taken in (a parameter of a function field or method) is contravariant: a `Sink<number>`
  stands for a `Sink<integer>`, since it takes every integer.
- A parameter that is read and written (a `mut` field, a `mut {T}`, a map's key) is invariant: the arguments must be
  the same type, and the error says so.
- A parameter that is not used is invariant, since a tag type (`Tagged<Meters>`)
  means it by its name alone.

The receiver of a class's method says nothing of the parameters, since a method is called on its own value. A function
field counts each parameter, its first too, since `b.f(other)` may pass it another value.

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

`local schema Name [[DDL]]` declares the tables a SQLite database holds. `Name` is two things: a value, which
[`Sqlite.open`] and [`Sqlite.memory`] of [`cosmic.sqlite`] take as `schema`, and a class of the handles that hold the
tables, which they give for it. A handle of `Name` is a [`Sqlite.Handle`] wherever one is wanted; a handle is no `Name`. The
checker runs the DDL, and reads SQL sent to a handle of `Name` against it, through parameters and fields alike:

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

A schema's handles are made by [`Sqlite.open`] and [`Sqlite.memory`] alone: a table literal of `Notes`, `v is Notes` and a
function written into `Notes` (`function Notes.f()`) are refused, since a handle's metatable is [`cosmic.sqlite`]'s. The
value `Notes` has the field `ddl`. A module exports a schema with `type Notes = Notes` in a record that takes no type
parameters. The record's table then holds the value too, so another module opens a handle of it with `{ schema = Store.Notes }`. A field typed
[`Sqlite.Schema`] holds a schema of no known tables, which opens a plain handle.

The DDL may also be written `local schema Name = <exp>`. The expression joins its parts with `..`. A part is a string
literal, a `<const>` local of the same block given one, or the `ddl` of another schema. That schema is a `local schema`
declared above (`Notes.ddl`), or one a record names (`store.Notes.ddl`). So a schema of one piece per table reads as
their join. A schema can also extend the schema of another module.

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
may be nil, and so may a union that holds one. So `(integer?) | (nil,
string)` is refused (`lists_overlap`): a `nil` first value would not say
which list the call returned.

A type parameter with a bound is never nil, since no bound holds `nil`.
`T is Some` says only that: it takes every type that is never nil, and
gives the body nothing more. So a counted loop and a length test show an
element of a `{T}`. A generic function returns `(T) | (nil, E)`
with it, and `(T | false) | (nil, E)` where "none" is a value. A type
that may be nil, or a type parameter with no bound, meets no `Some`
(`bound_unmet`).

A test against `false` drops `false` where it fails: after `if v ==
false then return end`, a `T | false` is a `T`. That is how a caller
takes "none" apart from a value of a type parameter, which has no tag
for `is`.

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
value. The test narrows the others. Where the value is nil, the failure
is an `E`. Where the value is not nil, the failure is nil. `if v`,
`v == nil`, `v == true` or `v == false` on any of the locals rules out
the lists that could not give it, and such a test of another local after
it rules out more. An assignment to one of the
locals ends this narrowing. An assignment of another such call to all of
them, in the same order (`n, why = first(more)`), begins it again.

- `if n then` tells the lists apart only where the value is never
  `false`. Where it may be `false` (a `boolean`), test `n ~= nil`.
- `assert(f())` works when exactly one list has a first value that is
  never nil or false, and each other list's first value is nil or
  false. Then it returns that list's values and raises the others'
  failure. Any other shape is refused (`alternatives_as_value`). So
  where the value may be `false` (`(boolean) | (nil, E)`), test it
  against `nil`.
- Where Lua keeps the first value alone (one name, `local text =
  f()`; an operand; an argument before the last), a call whose lists
  are told apart by a nil first value gives that value as an optional,
  and the failure is dropped: `local text = Fs.read(path)` is a
  `string?`, and `assert(f(), "message")` passes the value. A call
  whose lists are told apart by `false`, as `pcall`'s are, has no such
  value (`alternatives_as_value`).
- A call that may return a failure cannot be a statement on its own
  (`failure_ignored`), and neither can `local _ = f()`: one name that
  nothing reads drops the failure too. Bind its results, or discard
  them on purpose with `local _, _ = f()`.
- Neither can a call of the library that only computes a value:
  `s:upper()` on its own changes nothing (`value_unused`). Write
  `local _ = s:rep(n)` where the call is made to raise.
- A call that is the last argument passes on whichever list it returns
  where every parameter it fills is `any`: `print(f())` prints the
  value, or `nil` and the failure. `pcall(f)` returns `true` before
  each of the lists of `f`, or `false` and the error.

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
