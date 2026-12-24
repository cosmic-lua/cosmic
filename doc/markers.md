# markers and layout

what `bin/cosmic fix` and `cosmic check` hold every file to beyond the
type rules. a change that adds no finding needs none of it: `fix` writes
the layout and removes the markers that are stale.

## markers only fall

the checker still finds things in the tree that a rewrite has not
removed yet. each is held where it occurs, by a marker: a trailing
comment on the line the finding is reported at, naming the stage and the
codes, as in `local x = t[k] -- checked: map_field`. the stages are
`scoped`, `declared`, `checked` and `untyped` (`-- untyped: call`, a call
the checker gave no function); a line may hold several, in the one
comment (`-- declared: float_key -- checked: map_field, nil_not_allowed`),
and `code*2` holds two findings of a code on a line. a line that ends
inside a long string cannot take a comment, so its marker is a comment
of its own on the line above, which begins `-- checked:` and holds the
line below it. [`internal/build/markers.tl`] has the rules.

- a finding with no marker for its code on its line is refused by the
  compile of the module (by the tree check in a `.d.tl` and under
  `testdata/`, which nothing compiles): fix the code. a marker is
  never the fix, and none is ever added.
- a new rule of the checker that finds existing code lands with that code
  fixed. a marker written by hand for it (`-- <stage>: <code>`) is
  refused against the merge base, which held none of its code, and no
  file of counts exists to take a row.
- a marker whose finding is gone is stale. `bin/cosmic fix` removes
  it from the files it is given, and `cosmic check` names it. run `fix .`
  after a change that removes findings elsewhere and commit what it wrote.
- the markers only fall. the tree check `ceilings`
  ([`internal/build/ceilings_base.tl`]) counts each file's markers of each code and
  refuses a file that holds more than it did at the merge base with
  main, so a marker cannot be added, and one that is written over a
  line that moved is not new. it reads the base with git alone (`git
  grep` and `git cat-file`), with no run of the checker. CI runs it in
  a pull request and a train, against the merge base with
  main, where it fails when no base
  can be found (the step that finds it says why: run the job again), and
  `bin/cosmic check .` runs it locally against `git merge-base HEAD
  origin/main`, saying so when there is no `origin/main` (`git fetch
  origin main`) or no git checkout. a file renamed with markers loses
  them: the key is the path.
- code that moves keeps its markers, since they are on its lines. a
  change that moves a finding to another line moves its marker, and a
  marker left behind is stale where the finding is no longer.

a code none of whose findings remain is closed by that alone: no list
names it. a marker for a code no file held a marker of at the merge base
is refused by the ratchet, which says the rule has no exceptions and to
fix the code, so taking a code's last marker closes it, and a new rule of
the checker starts closed.

The examples a reader copies (`*_example.tl`) hold their findings by
markers too: a marker is part of the text `cosmic docs` shows, and
`cosmic check .` refuses a finding with none and a marker whose
finding is gone. A code block of a guide holds none, since a reader copies
the block: a finding there is fixed, and so is one in a file under
`ci/testdata`.

## teal layout

`bin/cosmic fix <paths>` lays out every Teal file it is given
([`internal.build.fix.format`]), and `cosmic check` fails on a file that is not
laid out or that the formatter refuses (a syntax error, a layout that
is not the same file, or one that is not a fixed point). run `fix` on
the files you changed and commit what it wrote. the rules, which the
formatter holds and a reviewer need not:

- spacing follows the syntax. one space around binary operators and
  after a comma, none before; `:` has none before and one after. unary
  operators hug their operand, except `not`. calls and indexes close up.
  tables are `{ a = 1, 2 }`, empty `{}`. an attribute follows its name:
  `local x <const>`. strings, numbers and types keep their bytes.
- indentation is 2 columns per block. `end`, `else`, `elseif` and
  `until` line up with their opener.
- a continuation line indents from the innermost open bracket: 2 more
  than the line that opened it, 4 in an `if` or loop header or a
  function signature. a closing bracket that starts a line sits level
  with the line that opened it. outside brackets a statement continues
  2 in.
- one statement per line. a block stays on one line only if each body
  holds at most one statement, that statement is not a block, an `if`
  has at most two branches, and the whole ends by column 100. otherwise
  it opens fully. a `for` loop always opens, except in code written as
  it stands (an `if` expression, a declaration on one line): its body
  begins its own line. a marker comment (`-- checked: code`) stays on
  the line it was on, so when a block opens, put the marker on the line
  of its finding. the formatter adds no other break and removes none;
  it does not wrap a long line.
- a line that starts with a binary operator moves the operator to the
  end of the line before.
- a table has a trailing comma if and only if it closes on its own line.
- blank lines collapse to one. there is no trailing whitespace, and the
  file ends with exactly one newline.
- a comment on a line of code is one space after it. a comment on its
  own line takes the indent of the code after it, or keeps its column
  shifted with its statement.

[`internal.build.fix.format`]: ../internal/build/fix/format.tl
[`internal/build/ceilings_base.tl`]: ../internal/build/ceilings_base.tl
[`internal/build/markers.tl`]: ../internal/build/markers.tl
