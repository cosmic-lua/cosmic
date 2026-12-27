# your first project

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

A cosmic project is a directory of modules, tests, examples and
programs. They are Teal files: typed Lua, documented at
<https://teal-language.org>. This guide builds a small project,
`tally`, that counts the words in a file, and shows where each kind of
file goes. Run the first build or test at the project's root, the
directory that holds the files below. After that, a verb run in a
subdirectory uses the root's tree if the last root build read Teal or
Markdown there or beneath it. In any other directory, such as one
created since that build or one with only scripts, a verb treats that
directory as its own project. There, a `require` of the project's
modules finds nothing, so run the verb at the root.

## the files

A file's name says what it is.

- `name.tl` is a library module loaded with `require("name")`. A
  directory `name/` holding an `init.tl` is the same module, called a
  package ([a package](#a-package)). Only files inside that package can
  require its other files.
- `name.tmpl` is a typed template ([`cosmic.template`]), built into the
  module `require("name")` with a `render` function. For example,
  `pages/home.tmpl` is `pages.home`, and `pages/init.tmpl` is `pages`.
  Nothing generated is kept. An error reports the template's line and
  the generated code's column.
- `name_test.tl` holds tests: each top-level `local function test_*` is
  one test. Nothing is returned or registered.
- `name_example.tl` holds worked examples: it returns a record named
  `Example`, with one function per example.
- `cmd/<name>/main.tl` is a program: it returns a function of `argv`,
  the words after the file on the command line.

`cosmic docs cosmic.layout` and `cosmic docs cosmic.entrypoint` say the
same in full.

A module shares a value by returning it for another module to `require`.
The build refuses `global` (`global x`, `global function`,
`global record`) and any `function f()` with no local `f` in scope,
reporting the declaration's line and column. It refuses them in `.d.tl`
files too. Put shared values in a module and require them.

A `.d.tl` file declares a module implemented in C and must include
`--- @kind binding` in its leading comment. The build refuses any
`.d.tl` file without that line and names the file. Put regular types or
code in a `.tl` file, which is checked and exists at run time.

## a library module

`cosmic docs` shows the leading comment of a module and the comment
above each function. A doc comment is the block of comment lines
directly above a declaration, a record field or an enum value. It uses
the `---` lines if there are any, otherwise the `--` lines, excluding
TODO lines. Trailing comments and comments inside a table constructor
are not doc comments. Document a table's entries on the record that
types it.

```teal file=tally.tl
--- Counting words in text.

local record Tally
end

--- The number of words in `text`, split on whitespace.
function Tally.words(text: string): integer
  local count = 0
  for _ in text:gmatch("%S+") do
    count = count + 1
  end
  return count
end

return Tally
```

## write a test

A test fails when it raises an error, so `assert` is the whole
vocabulary.

```teal file=tally_test.tl
local Tally = require("tally")

local function test_words()
  assert(Tally.words("a b  c") == 3)
  assert(Tally.words("") == 0)
end
```

## an example

An example is a test that `cosmic docs` also shows under each symbol
it calls, so it teaches as it checks.

```teal file=tally_example.tl
local Tally = require("tally")

local record Example
end

function Example.words()
  print(Tally.words("one two three"))
end

return Example
```

## a class with methods

A class is how a module makes values that carry methods. Declare its
methods inside the class, with `self` as the first parameter. A value is
a table literal typed as the class. There is no metatable to set, and a
method is always found. A module that offers such values declares what
they do in an interface and returns a record that names that interface.
Another module never sees the class itself.

```teal file=counts.tl
--- How many times each word appears in some text.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")

local record Counts
  --- One word and how many times it appeared.
  record Entry
    word: string
    times: integer
  end

  --- What a count of words does.
  interface Tally
    add: function(self: Tally, text: string)
    top: function(self: Tally): {Counts.Entry}
  end

  new: function(): Counts.Tally
  open: function(path: string): (Counts.Tally) | (nil, Failure)
end

--- Each word seen, and how many times.
local class Seen is Counts.Tally
  words: mut {string:integer}

  --- Counts each word of `text`, split on whitespace.
  function add(self, text: string)
    for word in text:gmatch("%S+") do
      self.words[word] = (self.words[word] or 0) + 1
    end
  end

  --- Every word seen, the most frequent first, then in byte order.
  function top(self): {Counts.Entry}
    local out: mut {Counts.Entry} = {}
    for word, times in pairs(self.words) do
      out[#out + 1] = { word = word, times = times }
    end
    table.sort(out, function(a: Counts.Entry, b: Counts.Entry): boolean
      if a.times ~= b.times then return a.times > b.times end
      return a.word < b.word
    end)
    return out
  end
end

--- Counts with no words in them yet.
function Counts.new(): Counts.Tally
  local made: Seen = { words = {} }
  return made
end

--- Counts the words in the file at `path`, or nil and why it could not be
--- read. A constructor that can fail returns `(Counts.Tally) | (nil, Failure)`.
function Counts.open(path: string): (Counts.Tally) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then
    return nil, why
  end
  local made: Seen = { words = {} }
  made:add(text)
  return made
end

return Counts
```

`Counts.open` shows the usual shape of a constructor that can fail. It
returns `(Counts.Tally) | (nil, Failure)`: either the value alone, or
nil and a [`cosmic.failure`] that says why. The constructor can return
the class value directly. A caller that cannot go on without the value
writes `assert(Counts.open(path))`. A caller that can handle the failure
tests its `kind` or `errno`.

A record declared inside another, like `Entry` here, is `Counts.Entry`
to every module. Writing `record Counts.Entry` outside the record's body
is refused. Another module names the types through the same `require`.
`local Counts = require("counts")` is the module, `Counts.Tally` is the
type of a value `Counts.new()` makes, and `Counts.Entry` is the nested
record. A module that only names the types and calls nothing writes
`local type Counts = require("counts")`.

```teal file=counts_test.tl
local Counts = require("counts")

local function test_top()
  local counts = Counts.new()
  counts:add("b a b")
  local top: {Counts.Entry} = counts:top()
  local first, second = assert(top[1]), assert(top[2])
  assert(first.word == "b" and first.times == 2)
  assert(second.word == "a" and second.times == 1)
end
```

## a fixture for a test

A literal gives every field of its record a value. When tests need a
record with many fields, do not write the literal in each test. A
function in the test file builds a whole record. It sets a plain value
for each field and takes a parameter for each field the tests are about.
A test then names only what it checks. The test can assign to a `mut`
field of that record.

```teal file=order_test.tl
--- An order, as a module of the project would declare it.
local record Order
  id: integer
  customer: string
  item: string
  quantity: integer
  cents: integer
  mut paid: boolean
end

--- What `order` costs, in cents.
local function total(order: Order): integer
  return order.quantity * order.cents
end

--- A whole order: `quantity` of an item at `cents` each, and a plain
--- value for every field no test here is about.
local function an_order(quantity: integer, cents: integer): Order
  return { id = 1, customer = "ada", item = "tea", quantity = quantity, cents = cents, paid = false }
end

local function test_total()
  assert(total(an_order(3, 250)) == 750)
  local order = an_order(1, 100)
  order.paid = true
  assert(order.paid and total(order) == 100)
end
```

## a program with commands

[`cosmic.flags`] reads the command line. The program's first word is a
command, `words` or `top`, and [`Flags.dispatch`] runs that command with
the words after it. `got.words[1]` is the file, not the command.

Each command's spec lists its options and whether each option takes a
value. Options can come before the file or after it. Any other option is
refused, so a typo is never read as a file name. If a refused option or
command is close to a known one, the error suggests it:
`tally top --limt 2` prints "did you mean --limit?".

`tally --help` and `tally top --help` print help built from the same
descriptions. A command can also set three fields for its help:

- `examples`: lines to type and what each does.
- `see`: the commands beside it.
- `group`: the section it is listed under in the program's help.

A program with no commands parses its options with
`Flags.parse(argv, 1, spec)` instead. [`cosmic.log`] writes what went
wrong to standard error under the program's name. The function's result
is the exit code.

```teal file=cmd/tally/main.tl
local Counts = require("counts")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local Tally = require("tally")

local log = Log.new("tally")

--- The file a command names, or standard input; nil once it has said
--- why it could not read it.
local function input(got: Flags.Parsed): string?
  local text, trouble = Fs.read(got.words[1] or "/dev/stdin")
  if text == nil then
    log:complain(tostring(trouble))
  end
  return text
end

local function show(entry: Counts.Entry)
  print(entry.word .. "\t" .. tostring(entry.times))
end

local commands: {string:Flags.Command} = {
  words = {
    about = "Counts the words of a file, or of standard input.",
    usage = "[options] [file]",
    spec = { ["--lines"] = { about = "count lines instead" } },
    run = function(got: Flags.Parsed): integer
      local text = input(got)
      if text == nil then return 1 end
      if got.set["--lines"] == true then
        local lines = 0
        for _ in text:gmatch("[^\n]+") do
          lines = lines + 1
        end
        print(lines)
      else
        print(Tally.words(text))
      end
      return 0
    end,
  },
  top = {
    about = "Lists the most frequent words.",
    usage = "[options] [file]",
    spec = { ["--limit"] = { value = "n", about = "list at most n words" } },
    run = function(got: Flags.Parsed): integer
      local limit = math.tointeger(tonumber(got.values["--limit"] or "10"))
      if limit == nil then
        log:complain("--limit takes a whole number")
        return 2
      end
      local text = input(got)
      if text == nil then return 1 end
      local counts = Counts.new()
      counts:add(text)
      for at, entry in ipairs(counts:top()) do
        if at > limit then break end
        show(entry)
      end
      return 0
    end,
  },
}

return function(argv: {string}): integer
  local ran, why = Flags.dispatch(argv, 1, commands, "tally")
  if ran == nil then
    log:complain(tostring(why))
    return 2
  end
  if ran.help ~= "" then
    print(ran.help)
  end
  return ran.code
end
```

```teal file=words.txt
the cat saw the dog
```

When a command needs more than one line of help, write it in a doc
comment. Move the commands into their own module, `commands.tl`, as
fields of the record it returns. Make each field a [`Flags.Command`]
under a `---` comment that says what a reader of `tally help top` needs
to know. Pass the commands by name and name the module that documents
them:
`Flags.dispatch(argv, 1, { words = Commands.words, top = Commands.top }, "tally", { pages = "commands" })`.

Then `tally help top` ends with the comment on the `top` field. The
program also responds to `tally docs <words>`, matching a documented
name or searching its doc comments and guides (`doc/guides/*.md`). Like
`cosmic docs` for the standard library, it corrects misspelled words.
`groups`, beside `pages`, orders the sections of the program's help.

`cosmic build` bundles three sets of project modules into each program
and no others:

- modules its main requires, directly or through another module
- every module under its own `cmd/<name>/`, except tests and examples
- the module a table literal names by a string as its `pages`
  (`{ pages = "commands" }`)

One program does not carry another program's main or modules that only
the other program requires. From the standard library, a program carries
the modules that its own modules require, directly or indirectly. If one
of your modules requires [`cosmic.store`], which reads modules by name,
the program carries all standard library modules.

The built file includes documentation for those of its modules that any
module can require, for modules under its own `cmd/<name>/`, and for its
`pages` module, so it serves its own documentation alone. Modules under
`internal/`, and modules private to another directory, stay out of its
documentation. The program carries the guides under `doc/guides/`. A
guide under `cmd/<name>/doc/guides/` replaces the guide of the same
name.

When run from source (`cosmic cmd/tally/main.tl docs`), the program
takes its documentation from the project's last build, for what it would
carry built and no other program. A test that asks for a command's help
or for `docs` reads the documentation of the modules it requires, and
declares this with `Test.policy { store_text = true }`.

## the verbs

```text
cosmic fix                                format every file, and check it parses
cosmic check                              fail on what fix would change, and write nothing
cosmic test                               run every test and example
cosmic cmd/tally/main.tl words words.txt  run the program
cosmic build                              write the tally program
cosmic docs tally                         what your own module offers
```

- `cosmic fix` rewrites each file in canonical layout, in place. Run it
  after editing.
- `cosmic check` fails on what `cosmic fix` would change, for a CI job.
- `cosmic test` builds the tree, runs each test, and skips any test
  whose code and inputs have not changed since it last passed.
- `cosmic cmd/tally/main.tl words words.txt` runs the program from
  source.
- `cosmic build` writes `tally` in the project's build directory,
  outside the project (`$XDG_CACHE_HOME/cosmic/trees/<key>/bin/tally`,
  or `~/.cache/cosmic/trees/<key>/bin/tally`). `COSMIC_BUILD_HOME` moves
  the `<key>` directories. `cosmic build` prints the executable's path
  on a line of its own.
- `cosmic build cmd/tally` writes only that program.
- `cosmic build -o dist` also copies each program to `dist/<name>`, a
  path a Makefile can name.
- `cosmic docs` lists your own modules with the standard library's.
  `cosmic docs Tally.words` shows a function with the examples that call
  it.

A file that does not compile does not stop a program that does not need
it from being written. The build then exits 4, names the file, and
removes the earlier executable of any program it could not write.

That `tally` is the whole program. Copy that one file to a supported
host with no cosmic on it, and it runs, even with an empty environment
(`env -i ./tally`). Supported hosts are:

- Linux x86-64: mainstream cores from Intel Haswell or AMD Excavator on,
  not Atom-class, Pentium or Celeron parts without AVX2
- Linux arm64: from Cortex-A55 or Neoverse N1 on (a Raspberry Pi 5, not
  a 4)
- macOS arm64

On a CPU without what its core needs, the launcher refuses and names the
missing features.

`file` calls `tally` a shell script because it starts as one: a /bin/sh
launcher with a core for each supported system and the program appended.
On a host's first run, the launcher copies that host's core into a
private cache: `~/.cache/cosmic/cores`, `~/Library/Caches/cosmic/cores`
on macOS, or `/tmp/cosmic-cores-<uid>` with no `HOME`.
(`cosmic help build` lists the rest.) The launcher then `exec`s the core
from there, so the process you start is the program's own and signals
reach it directly.

`cosmic build --host` writes a native executable for this system alone,
which needs no shell and writes no cache. Use it for a container with no
/bin/sh, or a host with nowhere to write. It writes the same
`bin/tally`, replacing the launcher build.

## trying it

This runs the verbs above on the files of this guide, each through
[`cosmic.child`], as the guide for the command line does. It builds with
`--host`, a native executable for this system with no launcher.

```teal
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")

local relaunch = assert(Proc.relaunch())
local env: mut {string: string} = {}
for name, value in pairs(Env.all()) do env[name] = value end
for name, value in pairs(relaunch.env) do env[name] = value end
env["COSMIC_TEST_SANDBOX"] = "0"
local function cosmic_in(dir: string, ...: string): Child.Result
  local argv = { table.unpack(relaunch.argv) }
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  return (assert(Child.run(argv, { env = env, fds = relaunch.fds, cwd = dir,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(120) })))
end
local function cosmic(...: string): Child.Result
  return cosmic_in(tmp, ...)
end
-- The test summary where there is one, else how the verb exited.
local function outcome(said: Child.Result, verb: string)
  local summary = (said.stdout or ""):match(verb .. ": %d+ tests? passed")
  -- Where it failed, what it said, so that a failure says which and why.
  local told = if said.code == 0 then "" else ":\n" .. (said.stderr or "") .. (said.stdout or "") end
  print(summary or (verb .. " exited " .. tostring(said.code) .. told))
end

outcome(cosmic("fix"), "fix")
outcome(cosmic("test"), "test")
print(((cosmic("cmd/tally/main.tl", "words", "words.txt").stdout or ""):gsub("\n$", "")))
print(((cosmic("cmd/tally/main.tl", "top", "words.txt", "--limit", "2").stdout or ""):gsub("\n$", "")))
local missing = cosmic("cmd/tally/main.tl", "words", "--nope")
print(missing.code, ((missing.stderr or ""):gsub("\n$", "")))
print(((cosmic("cmd/tally/main.tl", "--help").stdout or ""):gsub("\n$", "")))
local wrote = cosmic("build", "--host")
outcome(wrote, "build")
local program = assert(("\n" .. (wrote.stdout or "")):match("\n(/[^\n]+)"))
local built = assert(Child.run({ program, "words", "words.txt" },
  { cwd = tmp, stdout = "capture", timeout_ns = Clock.seconds(60) }))
print(((built.stdout or ""):gsub("\n$", "")))
outcome(cosmic_in(tmp .. "/cmd/tally", "test"), "test")
print((cosmic("docs", "tally").stdout or ""):match("^[^\n]*"))
```

```output
fix exited 0
test: 4 tests passed
5
the	2
cat	1
2	tally: words: no such option: --nope; `tally words --help` lists the options; usage: tally words [options] [file]
usage: tally <command> [options]

commands:
  top    Lists the most frequent words.
  words  Counts the words of a file, or of standard input.

Run `tally <command> --help` for a command's options.
build exited 0
5
test: 4 tests passed
tally (tally.tl)
```

## a package

A module that grows past one file becomes a package: a directory whose
`init.tl` is the module, with the files only it uses beside it.
`store/init.tl` is `require("store")`, and `store/query.tl` is
`require("store.query")`. Only a file inside `store/`, its test
included, can require `store.query`. Split a module this way instead of
using flat files that share a prefix (`store.tl` beside
`store_query.tl`). Every file at the root belongs to the whole project.
A file inside a package belongs to the package alone, so it can change
without breaking callers outside.

```teal file=store/init.tl
--- Notes, and a search over them.

local query = require("store.query")

local record store
end

--- Each of `notes` that holds `word`, in any case, in order.
function store.find(notes: {string}, word: string): {string}
  local out: mut {string} = {}
  for _, note in ipairs(notes) do
    for _, seen in ipairs(query.words(note)) do
      if seen == word:lower() then
        out[#out + 1] = note
        break
      end
    end
  end
  return out
end

return store
```

```teal file=store/query.tl
--- The words a search matches in a note.

local record query
end

--- Each word of `text`, split on whitespace and lowercased, in order.
function query.words(text: string): {string}
  local out: mut {string} = {}
  for word in text:gmatch("%S+") do
    out[#out + 1] = word:lower()
  end
  return out
end

return query
```

```teal file=store/query_test.tl
local query = require("store.query")

local function test_words()
  local words = query.words("Buy  MILK")
  assert(#words == 2 and words[1] == "buy" and words[2] == "milk")
end
```

```teal file=store_test.tl
local store = require("store")

local function test_find()
  local found = store.find({ "buy milk", "call Ana", "Milk the cow" }, "milk")
  assert(#found == 2 and found[1] == "buy milk" and found[2] == "Milk the cow")
end
```

A module outside the package that requires `store.query` is refused, and
the error names the entry to require instead. `cosmic docs` marks a
private module `(private to store/)` beside its first sentence. A member
meant for every module adds `--- @public` to its opening comment, and
`cosmic docs` omits that line. This example adds `report.tl`, a module
outside the package that requires `store.query`, and then opens
`store/query.tl` to it. `cosmic docs cosmic.layout.require` has the full
rule, including for an `internal/` directory.

```teal
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")

local relaunch = assert(Proc.relaunch())
local env: mut {string: string} = {}
for name, value in pairs(Env.all()) do env[name] = value end
for name, value in pairs(relaunch.env) do env[name] = value end
env["COSMIC_TEST_SANDBOX"] = "0"
local function cosmic(...: string): string
  local argv = { table.unpack(relaunch.argv) }
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  local said = assert(Child.run(argv, { env = env, fds = relaunch.fds, cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(120) }))
  return said.stdout or ""
end
-- The line that says how the tests went: the summary, or the first failure.
local function verdict(said: string): string
  return said:match("FAIL  ([^\n]*)") or said:match("test: %d+ tests? passed") or said
end
-- The index's line for store.query, its columns closed up.
local function listed(): string
  return ((("\n" .. cosmic("docs")):match("\n(store%.query [^\n]*)") or ""):gsub("  +", "  "))
end

print(verdict(cosmic("test")))
assert(Fs.write(tmp .. "/report.tl", table.concat({
  "--- How many words a note has.",
  "local query = require(\"store.query\")",
  "local record report",
  "end",
  "--- The number of words in `note`.",
  "function report.words(note: string): integer",
  "  return #query.words(note)",
  "end",
  "return report",
}, "\n") .. "\n"))
print(verdict(cosmic("test")))
print(listed())
local source = assert(Fs.read(tmp .. "/store/query.tl"))
assert(Fs.write(tmp .. "/store/query.tl", (source:gsub("\n", "\n--- @public\n", 1))))
print(verdict(cosmic("test")))
print(listed())
```

```output
test: 2 tests passed
report.tl: store.query is private to store/; only a file inside it may import it (its entry is store/init.tl), or the module can say `--- @public`, or `--- @tree` to be open to this tree's modules alone
store.query  (private to store/) The words a search matches in a note.
test: 2 tests passed
store.query  The words a search matches in a note.
```

## a module that only computes

A module that reads bytes from outside has no use for a file, a process
or the network. The line `--- @computes` in the module's opening comment
says so, and the build holds the module to it. Each module it requires
must have `--- @computes` too, as [`cosmic.html`] and [`cosmic.cbor`]
do. The module cannot use `print`, `load` or any other global that does
more than compute. The docs leave the line out.

```text
--- The title of a note.
--- @computes
local Fs = require("cosmic.fs")
```

```text
note.tl:3:12: this module says `--- @computes`, and `cosmic.fs` may do
more than compute (more_than_computes): take what it gives as a
parameter, or move the code that needs it to a module of its own; ...
```

The fix here is a function that takes the text, with the read left to
the caller. The line is a claim about the module's own code. A function
that a caller passes in does what the caller's code does, and a memory
fault in the C below is not contained. Hold a process that you do not
trust with [`cosmic.sandbox`].

## discarding a failure on purpose

A call that returns `nil, why` or `false, why`, or a `Failure?` alone,
must be handled: `cosmic fix` reports a result whose failure is ignored.
When the failure cannot matter, discard the results on purpose with
`local _, _ = call()`, or `local _ = call()` for a `Failure?` alone. The
usual case is a best-effort cleanup in a path that is already failing,
such as a `ROLLBACK` after a statement fails, where the first error is
the one to report.

```teal
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")

local function add(db: Sqlite.Handle, body: string): (true) | (nil, Failure)
  local began, trouble = db:run("BEGIN")
  if not began then return nil, trouble end
  local ok, why = db:run("INSERT INTO t (body) VALUES (?1)", { { text = body } })
  if not ok then
    local _, _ = db:run("ROLLBACK")
    return nil, why
  end
  return db:run("COMMIT")
end

local db = assert(Sqlite.memory())
assert(db:exec("CREATE TABLE t (body TEXT)"))
assert(add(db, "a"))
```

## what the checker holds a project to

The checker holds a project outside the tree to every rule, with no
ceiling. Fix each finding rather than counting it. A cast or an `any` is
not a fix. A finding names the file, the line and, for most forms, what
to write instead. Code written for Teal's own checker meets one form
with no finding: `-a ^ b` is read as Lua reads it, `-(a ^ b)`. Write the
parentheses the program means.

A value reaches `any` only as an argument to a parameter declared `any`
(`Json.encode_any(v)`). Storing a value in a field, a map or a local
typed `any` produces `any_use`. A table literal passed to an `any`
parameter is checked item by item, as if each item were passed to `any`.
Its items need no common type, so `Json.encode_any({ "x", 1, true })`
and `Json.encode_any({ rows = { { id = 1 }, { id = "b" } } })` pass.
Each item is still checked on its own, including a call's arguments and
a nested literal's shape. An item that may be nil is still refused
(`array_of_optional`), except one typed `any`. A literal of mixed items
given to `any` anywhere else is `any_use`, as any other value is. A
function with an `any` parameter takes every value, so you can pass it
where a narrower parameter is expected. For example, `tostring` works as
a `function(integer): string`.

[`cosmic.cbor`]: ../../cosmic/cbor.tl
[`cosmic.child`]: ../../cosmic/child/init.tl
[`cosmic.failure`]: ../../cosmic/failure.tl
[`cosmic.flags`]: ../../cosmic/flags.tl
[`cosmic.html`]: ../../cosmic/html.tl
[`cosmic.log`]: ../../cosmic/log.tl
[`cosmic.sandbox`]: ../../cosmic/sandbox/init.tl
[`cosmic.store`]: ../../cosmic/store.tl
[`cosmic.template`]: ../../cosmic/template/init.tl
[`Flags.Command`]: ../../cosmic/flags.tl
[`Flags.dispatch`]: ../../cosmic/flags.tl
