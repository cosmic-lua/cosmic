# markers and layout

`bin/cosmic fix` and `cosmic check` hold every file to rules beyond the
type rules. Most changes need none of it, because `fix` writes the
layout and removes stale markers.

## markers

Fix a checker finding in the code. A marker lets a finding stand. It is
a trailing comment on the line where the finding is reported, listing
the stage and the codes, as in `local x = t[k] -- checked: map_field`.
Only two kinds of file may hold a marker:

- A test (`*_test.tl`, or a file under `testdata/`), where the test
  passes a wrong value on purpose.
- A file listed in [`internal/build/marked_files.tl`], for the codes it
  lists, with a reason. These are the few places where cosmic trusts
  itself, such as a raw C function the loader hands over. A new row
  needs a reason that cannot be shown to the checker. A row limits which
  codes are allowed, not how many markers use them.

`cosmic check` refuses a marker in any other file, including an example
(`*_example.tl`). A code block in a guide holds no markers, and neither
does a file under `internal/ci/testdata` that a guide or a step runs.
Fix any finding there.

The stages are `scoped`, `declared`, `checked` and `untyped` (for
example, `-- untyped: call` for a call the checker gave no function). A
line may hold several stages in one comment
(`-- declared: float_key -- checked: map_field, nil_not_allowed`), and
`code*2` covers two findings of a code on one line. A line that ends
inside a long string cannot take a trailing comment. Put its marker on
the line above as its own comment beginning with `-- checked:`, which
applies to the line below it. [`internal/build/markers.tl`] has the
rules.

- Compiling a module refuses any finding with no marker for its code on
  its line. The tree check enforces this in `.d.tl` files and under
  `testdata/`, which nothing compiles.
- A new checker rule that finds existing code lands with that code
  fixed.
- A marker whose finding is gone is stale. `bin/cosmic fix` removes
  stale markers from the files it is given, and `cosmic check` reports
  them. Run `fix .` after a change that removes findings elsewhere and
  commit what it wrote.

## teal layout

`bin/cosmic fix <paths>` formats every Teal file it is given
([`internal.build.fix.format`]). `cosmic check` fails on a file that is
not formatted or that the formatter refuses (a syntax error, a layout
that is not the same file, or one that is not a fixed point). Run `fix`
on the files you changed and commit what it wrote. The formatter
enforces these rules, so a reviewer does not need to:

- Spacing follows the syntax. Put one space around binary operators and
  after a comma, with none before a comma. `:` has no space before it
  and one after it. Unary operators have no space before their operand,
  except `not`. Calls and indexes have no space before their opener.
  Tables are written `{ a = 1, 2 }` and empty tables `{}`. An attribute
  follows its name: `local x <const>`. Strings, numbers and types keep
  their bytes.
- Indentation is 2 columns per block. `end`, `else`, `elseif` and
  `until` line up with their opener.
- A continuation line indents from the innermost open bracket: 2 columns
  more than the line that opened it, or 4 in an `if` header, a loop
  header or a function signature. A closing bracket that starts a line
  lines up with the line that opened it. Outside brackets, a statement
  continues 2 columns in.
- Put one statement per line. A block stays on one line only if each
  body holds at most one statement, that statement is not a block, an
  `if` has at most two branches, and the whole line ends by column 100.
  Otherwise, the block opens onto multiple lines. A `for` loop always
  opens, except in code written as it stands (an `if` expression, a
  declaration on one line): its body begins on its own line. A marker
  comment (`-- checked: code`) stays on the line it was on, so when a
  block opens, put the marker on the line of its finding. The formatter
  adds no other line break and removes none. It does not wrap long
  lines.
- If a line starts with a binary operator, the formatter moves the
  operator to the end of the previous line.
- A table has a trailing comma if and only if it closes on its own line.
- Blank lines collapse to one. There is no trailing whitespace, and the
  file ends with exactly one newline.
- A comment on a line of code sits one space after the code. A comment
  on its own line takes the indent of the code after it, or keeps its
  column shifted with its statement.

[`internal.build.fix.format`]: ../internal/build/fix/format.tl
[`internal/build/marked_files.tl`]: ../internal/build/marked_files.tl
[`internal/build/markers.tl`]: ../internal/build/markers.tl
