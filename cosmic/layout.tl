--- Where a project's files go so cosmic finds them. Tests live in `<name>_test.tl`, examples in `<name>_example.tl`,
--- and modules are named by their path from the project root. Each field below describes one convention. Fields are
--- named for the files they shape (`tests`), not for verbs. The help of the verb, which `cosmic help test` shows, is
--- in [`cmd/cosmic/help/test.tl`].
local record Layout
  --- A worked example. A `<name>_example.tl` file must return a record literally named `Example`, with one field per
  --- example (`function Example.<name>(): ... end`). Both `<module>_example.tl` and `<module>_<topic>_example.tl`
  --- document `<module>`. A topic file pairs with the longest module name it starts with followed by `_`, so a
  --- module's examples can split across files (`json_yaml_example.tl` beside `json_example.tl`). `cosmic test` runs
  --- each example as a test. `cosmic docs <symbol>` shows the examples whose code calls that symbol, matched by
  --- content rather than by the example's name.
  Example: string
  --- `cosmic test` discovers and runs a `<name>_test.tl` file's own top-level `local function test_*` functions,
  --- which must be direct elements of the file and never inside another statement. No return value or registration is
  --- needed; the name alone is the rule. Its summary's "N ran, M stood" is [`test.Tally`]. Ran counts tests that ran
  --- and passed this time, not skipped ones. Stood counts tests settled from an unchanged prior verdict. Any edit to
  --- the test file, including a comment, runs its tests again. A comment in a module it imports runs them again only
  --- where the test is given that module's text; doc/testing.md ("the pure store") lists every case. Its top-level
  --- `local function bench_*(b: Bench.B)` functions are benches ([`cosmic.bench`]). `cosmic test` calls each once as
  --- a test, and `cosmic test --bench` times them.
  tests: string
  --- A project's own module is named by its path from the project's root, the working directory: `notes.tl` is
  --- `require("notes")`, `store/db.tl` is `require("store.db")`, and `store/init.tl` is `require("store")`. There is
  --- no registration and no search path. Tests, examples and cmd/<name>/main.tl require them the same way. Where a
  --- file sits decides who may require it. A file at the root, or in a top-level directory with no `init.tl`
  --- (`store/db.tl` beside no `store/init.tl`), is public. Any other directory is closed, so from outside it only its
  --- own `init.tl` may be required: `store/sql/init.tl` is `require("store.sql")`, while `store/sql/query.tl` is for
  --- files inside `store/sql/` alone. A top-level directory that has an `init.tl` is closed the same way. A nested
  --- directory with no `init.tl` has no entry at all. In a closed directory, `--- @public` in a module's opening
  --- comment opens that module to every module; the docs leave the line out. For a module under an `internal/`
  --- directory (`app/internal/db.tl`), Go's rule replaces the closed rule: only files under that directory's parent
  --- (`app/`) may require it, and `--- @public` does not open it. `--- @tree` opens a module of a closed directory to
  --- the project's own modules alone, so a program built from the project does not show it to its users. In a
  --- directory that is not closed, neither line has an effect. The build refuses a require that breaks these rules.
  --- `cosmic docs` marks such a module in its list as "(private to store/sql/)", "(internal to app/)" or "(for this
  --- tree alone)". A module can also put `--- @computes` in its opening comment to state that it only computes. It
  --- may then require only modules that state `--- @computes` too, and use no global that does more, such as `print`
  --- or `load`. Split a growing module into a package like this rather than into flat files of one prefix;
  --- doc/guides/project.md ("a package") shows one. `cosmic.*` belongs to the standard library, never a project, and
  --- its closed directories follow the same rules. Require the modules `cosmic docs` lists.
  require: string
  --- A guide is a Markdown file directly under doc/guides/ or doc/guides/internal/, and each guide is a test of its
  --- own. Each block tagged `teal` or `lua` is an example that compiles, and runs when a following block tagged
  --- `output` says what it prints. doc/guides/<name>.md is `cosmic docs doc.guides.<name>`, and a program built from
  --- the project carries it for its users. A guide under doc/guides/internal/ is for people working on the project:
  --- `cosmic docs` covers it there, and no program carries it. A program's own guide,
  --- `cmd/<name>/doc/guides/<guide>.md`, is a test too; that program alone carries it as the guide `<guide>`,
  --- replacing any project guide of that name. A guide's name holds no dot.
  guides: string
  --- A typed template is a `<name>.tmpl` file that the build turns into a module ([`cosmic.template`]). You import it
  --- by path like a `.tl` file: `pages/home.tmpl` is `require("pages.home")` and `pages/init.tmpl` is
  --- `require("pages")`, each exporting `render`. Nothing generated is checked in. A type error or template error
  --- carries the template's own line, as `pages/home.tmpl:12:` (its column is the generated code's). The build
  --- refuses a `.tmpl` and a `.tl` at one import path, like any two conflicting files. `cosmic fix` parses a template
  --- and never rewrites it.
  templates: string
  --- A static asset is any file under the top-level `static/` directory. Every executable of the project carries
  --- these files verbatim, and [`cosmic.web.static`] serves them. `static/css/app.css` is the asset `css/app.css`. A
  --- file under a program's own `cmd/<name>/static/` belongs to that program alone: `cmd/spam/static/css/app.css` is
  --- the asset `css/app.css` of `spam`, replacing `static/css/app.css`, and no other program carries it. When run
  --- from source (`cosmic cmd/spam/main.tl`), a program serves the same files from disk, with its own laid over the
  --- shared ones. Neither of these `static/` directories is a module namespace: a `.tl` or `.tmpl` under it is an
  --- asset, not a module, so it is not compiled, tested or required. There is no configuration; you set a mount's URL
  --- in the router, not in the file layout. The build refuses a file past 16 MiB, a name holding a control byte or
  --- any of `\ % ? #`, a path past 255 bytes, two names that differ only in case, and a link that leaves the project.
  static: string
end

local layout: Layout = {
  Example = "Example", tests = "tests", require = "require", guides = "guides",
  templates = "templates", static = "static",
}

return layout
