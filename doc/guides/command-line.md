# the command line

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

`cosmic` takes a verb, such as `test`, `check`, `fix`, `build` or
`docs`, or a path to a file to run. The examples here run `cosmic` and
show what it prints. The Teal examples start `cosmic` through
[`cosmic.child`], the way `cosmic test` starts its workers.
[`Proc.relaunch`] names the core it runs on and what the launcher would
hand it, so the start needs no shell.

## a one-liner

`cosmic -e '<chunk>'` runs a chunk of Teal against the standard library
without building a tree. The checker checks the chunk as a file, except
it allows unused names and `c and x or y` (a run is not a review, though
`cosmic fix` still refuses unused names in a file). If the checker
refuses the chunk, `-e` does not run it; `-e` prints the messages and
exits 4, the status for code that did not compile.

The chunk loads the standard library with a literal
`require("cosmic.json")`, as a file does. It loads the tool's own
modules the same way, except for the tool's raw tables and loaders,
which cosmic keeps private. It requires a module from the working
directory as a file at the root of that tree does: `require("util")`
reads `util.tl` (or `util/init.tl`) and checks it with the chunk.
Nothing is bound for the chunk.

The words after the chunk are its `...`, each a `string?`. If the chunk
returns an integer, `-e` uses it as the exit code. If the chunk returns
a table, `-e` prints it as JSON and exits 0. The chunk's last expression
is its return value, as if `return` stood before it:
`cosmic -e 'local x = 2 ; x + 1'` exits 3. A file's last expression is
its value too, but a file is a module and must have a declaration, so
`x + 1` is refused there (`export_not_declared`; `cosmic docs language`
has the rule).

```sh
cosmic -e 'print(select("#", ...), ...)' a b
cosmic -e 'return 3'  # exits 3
cosmic -e 'return { n = 1 }'
```

```output
2	a	b
{"n":1}
```

A file run finds its words the same way: the `...` of its top level.

```teal file=words.tl
print(select("#", ...), ...)
```

```sh
cosmic words.tl a b
```

```output
2	a	b
```

A chunk prints only what it prints. It gets no summary, as a file run
gets none.

## a file and its exit code

If a file returns a function, cosmic calls it with the words after the
file name. The integer the function returns is the exit code. A file
that returns nothing exits 0, and [`Proc.exit`] ends a run early with a
code.

```teal file=greet.tl
return function(argv: {string}): integer
  local name = argv[1]
  if name == nil then return 2 end
  print("hello, " .. name)
  return 0
end
```

```sh
cosmic greet.tl world  # prints "hello, world", exits 0
cosmic greet.tl        # exits 2
```

## a script run by its name

You can run a file by its own name, like a shell script. Mark it
executable and make its first line `#!/usr/bin/env cosmic`. The language
skips that line, as Lua does, so the lines after it keep their numbers
in errors and tracebacks. Only the first line, starting at the first
byte, is skipped, and only when it begins with `#!`. A `#!` anywhere
else is a syntax error. The language server leaves the line as it is.

The file is Teal, and its name ends in `.tl`. cosmic does not run `.lua`
files, and `require` does not find them. Running `cosmic hello.lua` says
that cosmic runs checked Teal, and tells you to rename the file to
`hello.tl` and run `cosmic fix` on it to see what the checker asks of
it.

cosmic checks the file and the modules of its project that it requires,
directly or through another, and runs it. It never reads the other files
of the project, so a broken one does not matter. It writes only its
compile cache, and a later run checks again only what changed. Such a
run checks less than `cosmic check` does: `cosmic help run` lists what it
lets pass.

These files run in a build of their whole project instead:

- a program's `cmd/<name>/main.tl`
- a `_test.tl` file
- a file that requires a template (`.tmpl`), a declaration (`.d.tl`) or
  a module that has the name of one of cosmic's own, directly or through
  another module
- a file in cosmic's own checkout

Setting `COSMIC_STANDALONE=0` makes any file build its project.

The first run of a program checks and compiles it, which can take
seconds in a web page or on a phone. To ship a program that starts at
once, compile it in advance, and name the file when you run it with the
same cosmic:

    cosmic compile --pack programs app/main.tl
    COSMIC_COMPILED=programs cosmic app/main.tl

## help for one verb

`cosmic help` prints a short index, one line per verb.
`cosmic help <verb>` prints that verb's usage, summary, options,
examples, and full text. Passing `--help` or `-h` anywhere on a verb's
line before `--` does the same. Help ends with no summary line, so
stdout holds only the help text and stderr is empty. `cosmic help exit`
says what the exit codes and summaries mean.

```teal
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")

-- Run it outside any tree, so no build is involved.
local dir = assert(Fs.mkdtemp("help-"))
local relaunch = assert(Proc.relaunch())
local env = Env.all()
for name, value in pairs(relaunch.env) do env[name] = value end
local argv = { table.unpack(relaunch.argv) }
argv[#argv + 1] = "help"
argv[#argv + 1] = "uses"
local result = assert(Child.run(argv,
  { env = env, fds = relaunch.fds, cwd = dir, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(10) }))
assert(Fs.remove_tree(dir))
local out = result.stdout or ""
print(out:match("^usage: cosmic uses[^\n]*"))
local verbs = 0
for line in out:gmatch("[^\n]+") do
  if line:match("^`cosmic [^`]*`: ") then verbs = verbs + 1 end
end
print(("%d verb"):format(verbs))
print(out:find("help: ", 1, true) == nil, result.stderr == "")
```

```output
usage: cosmic uses [options] <symbol> [path...] | --unused [path...]
1 verb
true	true
```

## paths narrow a verb

A verb takes paths to narrow it. `cosmic build cmd/hi` builds the tree
but writes only the programs under `cmd/hi`. With `--host`, as here, each
is this system's native executable, which runs with no launcher.

```teal file=cmd/hi/main.tl
return function(): integer
  print("hi")
  return 0
end
```

```teal file=cmd/bye/main.tl
return function(): integer
  print("bye")
  return 0
end
```

```teal
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")

local relaunch = assert(Proc.relaunch())
local env = Env.all()
for name, value in pairs(relaunch.env) do env[name] = value end
local argv = { table.unpack(relaunch.argv) }
for _, word in ipairs({ "build", "--host", "cmd/hi" }) do argv[#argv + 1] = word end
local built = assert(Child.run(argv,
  { env = env, fds = relaunch.fds, cwd = tmp, stdout = "capture", timeout_ns = Clock.seconds(60) }))
print("exit " .. tostring(built.code))
-- The build prints each program it wrote, a path per line.
local program = assert(("\n" .. (built.stdout or "")):match("\n(/[^\n]+)"))
local hi = assert(Fs.status(program)).exists
local bye = assert(Fs.status(Fs.dirname(program) .. "/bye")).exists
print(Fs.basename(program) .. ": " .. tostring(hi) .. ", bye: " .. tostring(bye))
local ran = assert(Child.run({ program }, { stdout = "capture", timeout_ns = Clock.seconds(10) }))
print(((ran.stdout or ""):gsub("\n$", "")))
```

```output
exit 0
hi: true, bye: false
hi
```

`test`, `check`, `fix` and `todos list` take paths the same way. `uses`
takes paths after its symbol. Other verbs take their own arguments:

- `docs`: words to search for
- `sql`: one statement
- `bom` and `pack`: a file
- `cache clean`: cache names
- `help`: a verb

[`cosmic.child`]: ../../cosmic/child/init.tl
[`Proc.exit`]: ../../cosmic/proc.tl
[`Proc.relaunch`]: ../../cosmic/proc.tl
