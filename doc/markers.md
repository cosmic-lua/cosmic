# markers and layout

what `bin/cosmic fix` and `cosmic check` hold every file to beyond the
type rules. most changes need none of it: `fix` writes
the layout and removes the markers that are stale.

## markers

a finding of the checker is fixed in the code. a marker lets one stand:
a trailing comment on the line the finding is reported at, naming the
stage and the codes, as in `local x = t[k] -- checked: map_field`. only
two kinds of file may hold one:

- a test (`*_test.tl`, or a file under `testdata/`), where it passes a
  wrong value on purpose.
- a file [`internal/build/marked_files.tl`] names, for the codes it names,
  with the reason: the few places where cosmic trusts itself, such as a
  raw C function the loader hands over. a new row needs a reason the
  checker cannot be shown. a row limits the codes, not how many markers
  hold them.

`cosmic check` refuses a marker in any other file, an example
(`*_example.tl`) among them. a code block of a guide holds none, and
neither does a file under `internal/ci/testdata` that a guide or a step runs: a
finding there is fixed.

the stages are `scoped`, `declared`, `checked` and `untyped`
(`-- untyped: call`, a call the checker gave no function); a line may
hold several, in the one comment (`-- declared: float_key -- checked:
map_field, nil_not_allowed`), and `code*2` holds two findings of a code
on a line. a line that ends inside a long string cannot take a comment,
so its marker is a comment of its own on the line above, which begins
`-- checked:` and holds the line below it. [`internal/build/markers.tl`]
has the rules.

- a finding with no marker for its code on its line is refused by the
  compile of the module (by the tree check in a `.d.tl` and under
  `testdata/`, which nothing compiles).
- a new rule of the checker that finds existing code lands with that code
  fixed.
- a marker whose finding is gone is stale. `bin/cosmic fix` removes
  it from the files it is given, and `cosmic check` names it. run `fix .`
  after a change that removes findings elsewhere and commit what it wrote.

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
[`internal/build/marked_files.tl`]: ../internal/build/marked_files.tl
[`internal/build/markers.tl`]: ../internal/build/markers.tl
