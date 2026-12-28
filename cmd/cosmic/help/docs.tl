--- `cosmic docs [options] [words...]`: prints what the database says about them. It finds the tree as `test` does.
---
--- What it looks up:
---
--- - A symbol ([`Fs.read`], `read`).
--- - A module ([`cosmic.fs`], or `fs` for its last name). A module page lists the signature of each function the
---   module offers before the rest of its prose.
--- - A guide, by the name of its file (`command-line`). If a verb or a module has the same name (`sql`), the guide
---   comes after it. [`doc.guides.sql`] selects the guide alone, and `sql#<heading>` a section of it.
--- - A name that several things have (`read`). It lists one per line, each with its module. If one of them is a module,
---   it shows the module whole first.
--- - Words to search the documentation for. It lists one match per line, best first. A single match is shown whole.
--- - Several qualified names (`Fs.read Fs.write`), looked up in turn. Other words are searched for together.
--- - A word that no documentation contains. It treats the word as a misspelling and searches for the nearest word
---   that appears in the docs. For a name with dots that nothing has, it shows the near members of that module or
---   type, or else what has the last part as its name. The
---   page says which word it searched.
--- - With no words, it lists the modules and what each is for. A project's own modules come first, then the standard
---   library's and the guides. Verb pages are left out in a project because `cosmic help` lists them. With `cosmic`,
---   it lists the standard library's modules.
---
--- `cosmic docs skill` prints a SKILL.md file for a coding agent that writes cosmic programs. Keep it where the agent
--- reads its skills. It is a guide that opens with front matter, printed as written.
---
--- JSON output:
---
--- - `--json` prints one JSON object per line for every entry found, each with its whole text. Every object has the
---   keys query, exact, module, symbol, kind, signature and text. When an entry has them, it also includes file,
---   line, verb and respelled.
--- - With no words, or with `cosmic`, it prints each module that the page lists.
--- - It prints no summary on standard error, except for a stale result (see "Which tree it reads").
--- - To filter the objects, compose with `cosmic sql`, as `cosmic json` does:
---   `cosmic docs --json Fs.read Fs.write | cosmic sql "SELECT symbol, line FROM docs WHERE kind = 'function'" docs=- --as ndjson`.
---
--- A website:
---
--- - `--book` prints one JSON object that holds all documentation for this cosmic binary, and none of a project's.
---   `pages` has a page for each module, guide, verb and checker code, keyed by its site address (`docs/cosmic.csv`,
---   `guides/sql`, `help/test`, `errors/nil_not_allowed`), plus a list page for each kind (`docs`). A page has a
---   title, a one-sentence `about`, and its Markdown with links using those addresses after a `/`.
--- - `names` maps each name to its address, and `version` identifies this cosmic binary. `programs` holds the
---   examples that run in a browser, keyed by name, and the Markdown links each at `/try/<name>`.
---
--- What a doc is:
---
--- - A doc is the run of comment lines directly above a declaration, a record's field or an enum's value. It uses the
---   `---` lines when present, and otherwise the `--` lines. It omits TODO lines and the build's `--- @` tags.
--- - A trailing comment and a comment inside a table constructor are not docs. The record that types a table
---   documents its entries.
--- - When a module returns a record, a function declared as a field and defined as `function Record.f` shows the
---   field's doc. If the definition has a `---` doc of its own, it shows that doc instead. Its place is the
---   definition.
---
--- Which tree it reads:
---
--- - If the build directory holds a working database or a projection, it builds the tree first, as `test` does
---   without running tests. It then prints the docs of the tree as it stands. Any run that builds or stages there,
---   including `todos` and `lsp`, creates a working database or projection.
--- - If the build directory holds neither, it builds nothing and prints cosmic's own docs. It says that the directory
---   has not been built.
--- - If the tree does not build, it prints the docs of the last build. It does the same when it leaves the build
---   alone because another run holds it or the working database belongs to another tool. The summary says so and why,
---   and each `--json` object has `"stale": true`.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "show or search symbol and module docs",
  usage = "[options] [words...]",
  examples = {
    { line = "Fs.read", about = "show one symbol's docs and examples" },
    { line = "--brief cosmic.fs", about = "list what a module offers, a line each" },
    { line = "cosmic.fs", about = "a module, with its prose" },
    { line = "command-line", about = "a guide" },
    { line = "read a file", about = "search by words" },
    { line = "--book", about = "print every page as JSON" },
    { line = "skill", about = "print a SKILL.md for an agent that writes cosmic programs" },
  },
  spec = {
    ["--brief"] = { about = "print one line per function (its signature and first sentence), for a module each function it offers, or one line per module with no query" },
    ["--book"] = { about = "print all docs, for every name, as one JSON object for building a website" },
    ["--json"] = { about = "print one JSON object per entry found (ndjson), not the page" },
  },
}

return command
