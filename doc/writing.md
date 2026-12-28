# writing

These rules cover all prose in cosmic: docs, doc comments, line
comments, the instructions in `AGENTS.md`, and the text a program shows
(help, errors and labels). The rules in the first
section hold for all of it. The sections after add what docs, comments
and links need.

## the rules

1. **Correct.** Prose matches the code as it is. Check every name, path,
   flag, count and cross-reference. When prose and code disagree, one is
   a bug: see "docs are always right" for a doc and "comments" for a
   comment.
2. **Necessary.** Prose says what the code does not show: a reason, an
   invariant, a contract, a hazard. Delete prose that restates the code.
3. **Clear.** One reading is enough. See [voice and
   language](#voice-and-language).
4. **Concise.** Keep prose as long as the idea, no longer. Cut any
   clause that repeats the one before it and any qualification the
   reader does not need to act.
5. **No history.** Prose describes the thing now, not how it got that
   way. Do not write "used to", "previously", "no longer" or "we
   changed", and do not include commit, PR or issue numbers or debugging
   stories. A `TODO:` is not history: it names a gap and what it waits
   on ([todo comments](#todo-comments)), and stays.

## docs are always right

A doc describes either the current state or an intended one. Either way,
when the code and the doc disagree, the code is wrong and the code
changes. Never edit a doc to match a bug.

Label intended behavior that is not yet built as intended. An example
that cannot run yet uses `skip=intended`.

## every example runs

A doc includes examples. The build compiles every example and runs it
when it says what it prints. The only exception is an explicit skip with
a reason.

An example follows the Go model: a function-sized unit with its own
scope. A doc compiles to one Teal file with the same shape and discovery
as a hand-written test file. Each example becomes its own function, not
a shared chunk. Because of that, a `return` at an example's end is an
ordinary function return, and two examples declaring the same local name
never collide. The compiled file is a plain test file. The same runner
runs it under the same assertion and eventual isolation, with no doctest
machinery of its own.

- A fenced block tagged `teal` or `lua` opens an example and becomes a
  function's first statements. A block tagged `teal continue` adds
  statements to the previous example's function. Both compile under the
  checker.
- A block tagged `teal file=<path>` defines a file in the example's
  project instead of statements in its function. A multi-file guide is
  one example with several files and one entry block (the block without
  `file=`). The entry runs with `tmp` in scope, holding the path to the
  fresh directory with those files, so it can read a file with
  `tmp .. "/<path>"`.
- A block tagged `output` after an example gives what the entry prints.
  The runner captures that output and asserts it line by line as the
  function's assertion. An example with no `output` block compiles and
  does not run.
- A block tagged `teal skip=<reason>` produces only a comment with the
  reason and no function. `skip=intended` marks an example that waits on
  work not yet done. `skip=network` marks one that needs a host the
  build does not have. A shebang line is real only as a file's first
  line, so it is always a skip: shown for reading, never run.
- A block tagged `sh` holds command lines for a reader's shell. Each
  line that is not blank or a `#` comment runs `cosmic` in the example's
  directory (where its `file=` blocks live), splitting the arguments as
  a shell does. No shell runs these lines, so the runner refuses any
  command other than `cosmic`. It also refuses each of
  `` |&;<>()$`*?[]{}~ `` outside quotes, and `$` or `` ` `` inside double quotes. Show lines
  that use those in a `text` block.
- A `sh` block followed by an `output` block runs, and the runner
  asserts its stdout against that output. Stderr is not shown. Each line
  must exit 0, or the status named by a trailing `# exits <n>`; any
  other status fails the example. A `sh` block with no `output` block
  does not run. A `cosmic test` command inside a `sh` block runs its
  tests unsandboxed, inside the example's own sandbox. A doc with a `sh`
  block declares the `cosmic` profile in its policy line (below) so its
  examples can start `cosmic`.
- A block tagged `text` is prose in a box. Nothing runs.
- A line
  `<!-- policy: profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->`,
  alone and outside any fence, declares the policy for the doc's
  examples and what they read beyond their default inputs, like
  `Test.policy { ... }` in a test module ([`cosmic.test`]). It renders
  as nothing, and a doc has at most one.

The build keys each example by content hash like any test and records
its verdict beside the tests. A doc whose example fails is a failing
gate. A skip that is not needed is a lint finding.

## docs are short and stand alone

A doc says one thing. A reader gets what they need from that doc without
opening another, except by a link they choose to follow. Prefer a second
short doc to a long one.

A doc states what something is for and the details a reader needs to use
it.

## voice and language

All of cosmic has one voice: an engineer who tells a colleague what is
true and what to do. It is calm, exact and plain. It is the same in a
guide, a comment, a help text, an error and a screen. The language is
about 80% of the way to ASD-STE100, Simplified Technical English.

The voice:

- Speak to the reader as "you" when they do something. Name the thing
  that acts in all other sentences: "the build fails", "cosmic writes
  the file". Do not write "we", "let's" or "I".
- Use the present tense and the active voice.
- Tell the reader what to do with a command: "Run `cosmic fix`". Do not
  write "please", "simply", "just" or "easily".
- State facts. Write "the build fails", not "the build should fail".
  Give no praise, jokes, idioms or figures of speech.
- Start a sentence with a capital letter, unless it starts with a
  name in lower case (cosmic, main). Headings are in lower case.

The language:

- Put one idea in a sentence. Keep a sentence under about 25 words.
- Put the main point first, then its condition or its reason. When a
  step has a condition, put the condition first: "If the check fails,
  run it again".
- Use the short, common word: "use" and not "utilize", "before" and not
  "prior to", "if" and not "in the event that", "to" and not "in order
  to".
- Say the thing, not a name for the thing. Expand an acronym once.
- Repeat a noun if "it", "this" or "one" could mean two things.
- Keep the small words ("the", "that", "is") in full sentences.
- Break a chain of dashes, colons and semicolons into sentences. Use no
  long dash.
- Make a list when a sentence gives three or more conditions or steps.
- Give an example in place of a paragraph of description. In a doc, the
  example runs.
- Use one term for one concept, and one concept for one term. The
  [glossary](#glossary) sets the terms that drift. New text uses them, and a change to old text moves it to
  them.

Each kind of text has its own form:

- **An error** says what is wrong, then what to do about it. It gives the
  value that it refuses. It does not blame the reader or say sorry.
- **A help text** starts with a verb: "list the files", "write the
  edits". A one-line help text has no capital at its start and no period
  at its end.
- **A label** on a screen is one to three words. A button is a verb.
- **A doc comment** of a function starts with what the function does:
  "Returns the size", "Writes `data` to `path`". That of a field says
  what the field holds, and may be a phrase: "The size in bytes."

### patterns to avoid

These patterns are common in cosmic's older text. Each makes a reader
stop and work out what a word stands for. In each pair, the second line
is the better one. It is often no shorter: add the words that save a
second reading.

A noun phrase or a question word in place of the verb:

```text
--- The Proxy-Authorization of `proxy`; nil where it names no user.
--- Returns the Proxy-Authorization header value for `proxy`, or nil if it names no user.
```

"One", "none", "it" or "that" in place of the noun:

```text
renew first one that expires within this, such as 30d
first renew a certificate that expires within this duration, such as 30d
```

"Where" for a condition. Write "if", or "when" for an event. Keep
"where" for a place:

```text
--- The session to the server `name` of `set`, started where none is.
--- Returns the session for server `name` in `set`, opening a session if none is open.
```

"As" or "for" for a reason. Write "because":

```text
--- Only such a waiter is handed the reading, as a notice sent while none waits is lost.
--- Only a parked waiter is handed the reading, because a notice sent while no task waits is lost.
```

"Or nil and why". Say what the function returns, and when:

```text
--- All of standard input, or nil and why it could not be read.
--- Reads and returns all of standard input. Returns nil and an error message if reading fails.
```

A roundabout phrase in place of the usual term:

- "the most bytes": "the maximum number of bytes"
- "how deep a schema is read": "the maximum nesting depth of a schema"
- "nil for `x`": "defaults to `x`"
- "`failed` is told of each connection": "`failed` is called for each
  connection"
- "the body of the function": "the function body"
- "is there already": "already exists"
- "is no directory": "is not a directory"
- "but for": "except"

Clear words can still be wrong. When you make a text shorter or split a
sentence, check that you did not:

- drop a condition, an "only", a limit or what a failure returns
- add a "because" or a "so" that the code does not support
- turn what a function returns into an action that it does not perform
- replace an exact limit or a constant's name with a vague word

### glossary

- **returns**: what a function gives back. Not "answers", which reads as
  a reply. "returns nil and a failure", "returns true".
- **raises**: an error that unwinds the stack. Not "throws" or
  "complains".
- **fails**: a check, a test or a command that does not pass. A function
  that returns nil and a Failure "fails". One that raises "raises".
- **lists**: gives several items. Not "names" for more than one.
- **is responsible for**: not "answers for".

## comments

A comment says what the code cannot: why it is this way, what it
guarantees, what it assumes, and what would break if it changed. A
reader who has the code in front of them learns something from each
comment.

This holds for every comment in the tree: Teal and Lua (`--` and `---`),
C and Zig (`//`, `/* */`, `///`), shell and YAML (`#`). `vendor/` is
third-party code and is never edited.

A comment that disagrees with the code is a bug. Fix whichever is wrong.
If the code is wrong, that is a separate change with a test, not a
comment edit.

A regression test's comment says what failure it guards against, in the
present or conditional, not what the code once did.

When a comment exists because the code is hard to follow, write clearer
code (a better name, an extracted function, a named constant or a
simpler branch) and drop the comment. Keep such a refactor small, local
and behavior-preserving. A larger one is its own change.

### doc comments

`cosmic docs` shows doc comments as reference. A doc comment is a `///`
block in Zig, the comment block above a public C function, or in Teal
the run of comment lines directly above a declaration, a record's field
or an enum's value. In Teal, `cosmic docs` uses the `---` lines when
present, and otherwise the `--` lines. Trailing comments and comments
inside a table constructor are not doc comments, so document a table's
entries on the record that types it. Write a Teal doc comment with `---`
so a `--` note beside it stays out.

A doc comment says what a caller needs: what the function takes and
returns, how it fails, and what it guarantees. Write it in prose and put
a parameter name in backticks when you refer to it. The signature gives
the names and types, so `@param` and `@return` lines are refused. A
string that holds bytes instead of text uses [`Codec.Bytes`] in the
signature, so the signature says that too. Do not describe the
implementation unless the caller must know it. A module's leading `---`
block says what the module is for and the rules that hold across it.

When a module returns a record that declares a function as a field and
defines it as `function Record.f`, document it once on the field, where
a reader of the record looks. `cosmic docs` shows the field's doc unless
the definition has its own `---` doc, which wins. A `--` note above the
definition does not displace the field's doc.

### examples

A comment that restates the code:

```text
-- Close the descriptor and return the error.
sys.close(fd)
return nil, trouble
```

Delete it. When a line needs its reason, give only the reason:

```text
-- Before anything can fail: `finish` measures from it.
job.started_ns = Clock.monotonic_ns()
```

A comment that repeats itself:

```text
--- Writes all bytes, replacing the path. This is the whole-file alternative
--- to io.open/io.write. Replaces a file atomically for readers, and leaves the old contents in
--- place if anything before the rename fails. This provides atomic visibility,
--- not crash durability: neither the file nor its directory is synchronized.
```

"replacing", "replaces" and "atomic" each appear twice. One pass:

```text
--- Writes `data` to `path` through a temporary file and a rename: a
--- reader sees the old contents or the new, never a mix, and a failure
--- before the rename leaves the old file. Nothing is synced, so a crash
--- can still lose the write.
```

Narrative in a regression test:

```text
local function test_download_never_writes_through_a_planted_part_file(tmp: string)
  -- it used to open path .. ".part" with O_TRUNC, following a symlink
  -- someone else put there, and sharing it with a concurrent download
```

Say what the test guards against:

```text
local function test_download_never_writes_through_a_planted_part_file(tmp: string)
  -- Opening path .. ".part" with O_TRUNC would follow a symlink planted
  -- there and share the file with a concurrent download.
```

Too dense to read once:

```text
--- Whether the running binary's database was compiled or written by
--- other code than it carries: a stale tool rebuilding itself compiles
--- the tree and writes the new tool's database with its own compiler and
--- writer, and when either is not the tree's (`work.Identities`), the new
--- tool compiles and writes it again itself, once, so the tool a rebuild
--- leaves is the one a boot writes. A tool whose database names neither
--- was written by a binary from before they did, and is unsettled too.
```

Split the answer from the reason, one idea per sentence:

```text
--- Returns true if the running binary's database was compiled or written
--- by code other than the compiler and writer it carries
--- (`work.Identities`). A rebuild uses the stale tool's compiler and
--- writer, so the rebuilt tool compiles and writes its database once
--- more itself; then it matches what a boot writes. A database that
--- records neither identity is unsettled too.
```

A comment standing in for a name:

```text
if (n > 4096) /* longer than a page: read it in chunks */
```

Name the constant and the comment is not needed:

```text
enum { page_size = 4096 };
if (n > page_size)
```

A comment kept as it is, because it says why, which the code cannot:

```text
-- A regular file says how big it is, so its bytes come in one read
-- into one string of that size; chunks follow only for whatever it
-- holds past that, or for a file that does not say (a pipe, /proc).
```

## todo comments

Leave a `TODO:` the moment one is due, not at the end of the work. A
`TODO:` is due when a change settles for less than the right fix because
something is missing (an API, a binding, a module or a patch the
bootstrap pin lacks). Put it where the better fix would go and name what
it waits on ("once cosmic.sys carries ftruncate"), so the workaround can
be found and undone. A `TODO:` is also due for a gap you meet along the
way and leave alone. Say what is wrong and what the fix would be.

A `TODO:` whose fix cannot be made yet still goes in now, naming the
unmet dependency ("once #2011 merges"). One that waits on the bootstrap
pin says "once internal/ci/cosmic-driver.pin names ...", word for word,
so the change that moves the pin finds it. In a doc comment, put a
`TODO:` in a separate `--` comment set off from the doc by a blank line.

A feature no caller needs yet is not a `TODO:`. Log it in the todo
folder outside the tree (`cosmic todos --overlay <dir> add`), or leave
it out. A limit decided for good is a plain comment with the reason it
stays. A gap named anywhere else (a reply, a summary or a "known limits"
line in a PR description) is a `TODO:` not yet written. Write it in the
code first.

When the work is done, list every `TODO:` you added in the summary and
the PR description ([`doc/contributing.md`]).

## links

A comment or a Markdown file links to what it names with `` [`x`] ``,
`[text](target)`, or `[text][label]` paired with a `[label]: target`
line. `cosmic fix` fails on a link that does not resolve. It also
rewrites a code span that names one symbol or file in full into a link,
and `cosmic check` fails on each span it would rewrite.

A name in backticks that names nothing, and brackets in any other shape,
are prose. So is a line that opens like a definition and gives a number
(`[1,0,0]: -25.0`) or goes on in words (`[0]: the first slot`).

A name with no `.` or `:` resolves only to a declaration in its own
file, the Lua standard library or a file. Write another module's symbol
in full ([`cosmic.fs.read`]). A private symbol is linked from another
file only in full, so a new private name breaks no link elsewhere. A
shortcut that matches two things fails, so spell it in full.
[`internal/build/links.tl`] holds the rules, the order of resolution and
what counts as prose.

```text
--- Reads the file whole with [`Fs.read`]; the store is described in
--- [the design](doc/design.md#the-database).
```

## auditing

1. Work in a worktree of its own and boot it ([`doc/contributing.md`]).
2. Read each file whole. Judge a comment against the code around it, and
   a cross-reference against what it names (`bin/cosmic docs`,
   `bin/cosmic uses`, grep).
3. Fix what fails the standard, and leave what meets it alone. Churn
   costs reviewers. [`cmd/polish/main.tl`] asks a model for the new
   words (`bin/cosmic cmd/polish/main.tl --help`). It can change the
   meaning of a sentence, so compare each edit with the old text and the
   code.
4. A comment that is wrong because the code is wrong is a bug report,
   not a comment fix. Leave the comment, add a `TODO:` naming the
   defect, and list it in the PR.
5. A comment edit in a harness module
   ([`internal/build/harness_epoch.tl`]) moves no digest, because the
   harness is held by its bytecode without debug information. Do nothing
   more, and do not bump `epoch`.
6. Open one PR per coherent part of the tree, titled
   `<area>: audit comments`. Its description lists the kinds of change
   made with a few examples, any refactor, and any defect found.

[`cmd/polish/main.tl`]: ../cmd/polish/main.tl
[`Codec.Bytes`]: ../cosmic/codec.tl
[`cosmic.fs.read`]: ../cosmic/fs.tl
[`cosmic.test`]: ../cosmic/test.tl
[`doc/contributing.md`]: contributing.md
[`internal/build/harness_epoch.tl`]: ../internal/build/harness_epoch.tl
[`internal/build/links.tl`]: ../internal/build/links.tl
