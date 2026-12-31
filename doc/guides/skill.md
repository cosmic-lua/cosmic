---
name: cosmic
description: Write, run, check and test programs in cosmic, a typed Lua (Teal) with its standard library in one executable. Use it when a task has a .tl file, a cosmic project or the `cosmic` command.
---

# Write cosmic programs

<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

`cosmic` is one executable. It holds a typed Lua, its checker and a
standard library, `cosmic.*`. It installs no packages. Do not write from
memory of Lua or Teal: some of the language differs, and Lua's `io`,
`os` and `debug` are absent.

## Read first

Read these once in a session, before the first program:

- `cosmic docs language`: the rules of the types, each with a program
  that follows it.
- `cosmic docs project`: the files of a project, its tests and its
  programs. Read it when the task is more than one file.
- `cosmic docs cosmic`: a line for each module of the library.

## Look names up

Never guess the name of a function, a field or an option. Look it up:

- `cosmic docs --brief cosmic.fs` lists what a module offers, a line for
  each function.
- `cosmic docs Fs.read` shows one function with its examples, and
  `cosmic docs cosmic.fs` a whole module.
- `cosmic docs read a file` searches by words, and `cosmic docs read` by
  a name. Each lists its matches, a line for each.
- `cosmic help <verb>` lists the options of a command.
- `cosmic sh` is a POSIX shell with its commands built in.
  `cosmic sh --inferno` is the shell of Inferno. Run
  `cosmic sh --inferno --help` before you write for it.

An error often gives the name that is there ("did you mean"). Copy it
from the error.

## Write, run, fix

1. Write the file. A call that may fail returns its value, or nil and
   why. Test for nil, or end the call with `!`, which raises with the
   reason.
2. Run it: `cosmic count.tl notes.txt`. The checker reads the program
   first. A program that it refuses does not run, and the exit status is 4.
3. Read every line of the refusal. Each gives a place, a rule and a fix,
   and has a code in brackets, such as `(nil_not_allowed)`.
   `cosmic docs nil_not_allowed` explains that code.
4. Fix the cause, and run it again. `cosmic check count.tl` reports how
   many errors `cosmic fix count.tl` can fix. Run `cosmic help fix` to
   see which errors it fixes, such as a missing `mut`, `tostring` or
   `ipairs`.

```teal file=notes.txt
one two
three
```

```teal file=count.tl
local Fs = require("cosmic.fs")

local path = ...
if path == nil then error("name a file") end

local words = 0
for _ in Fs.read(path)!:gmatch("%S+") do
  words = words + 1
end
print(path .. ": " .. tostring(words))
```

```sh
cosmic count.tl notes.txt
```

```output
notes.txt: 3
```

Never make an error go away without a fix:

- Do not add a marker comment (`-- checked: ...`) to a line.
- Do not cast a value to the type that is wanted. Test it with `~= nil`
  or `is`, and the checker narrows it.
- Do not remove a check or a test that fails.

## Test

A test is a `local function test_*` in a file that ends with `_test.tl`.
It fails when it raises.

```teal file=words.tl
--- Counts words.

local record Words
end

--- The number of words in `text`.
function Words.count(text: string): integer
  local n = 0
  for _ in text:gmatch("%S+") do
    n = n + 1
  end
  return n
end

return Words
```

```teal file=words_test.tl
local Words = require("words")

local function test_count()
  assert(Words.count("one  two") == 2)
  assert(Words.count("") == 0)
end
```

At the root of the project, `cosmic test --list` checks the tree and
lists its tests:

```sh
cosmic test --list
```

```output
words_test.tl:test_count
```

The commands for the rest of the work:

- `cosmic fix <files>` lays the files out.
- `cosmic test` checks the tree and runs the tests that a change
  reaches.
- `cosmic build <program>` makes one executable of a program.

Before you say that the work is done, run `cosmic fix` and `cosmic test`,
and say what each printed.
