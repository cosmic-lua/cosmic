--- The schema of the working database, `build.db` ([`internal.build.work`]), in a module of its own, which requires only
--- [`lang.analysis_schema`]: a module that [`internal.build.work`] requires may take a handle of it by its type without requiring
--- [`internal.build.work`] back. The modules of the compiler, analyzer, and writer identities (plans, derivation,
--- identity, link_index, and the importer) take it by type too, so the checker reads their SQL. An edit to these
--- tables moves those identities, which is right because it changes what they read.

local analysis_schema = require("lang.analysis_schema")

--- The statements of the stage: `meta` to `tool_discovery`.
local STAGE <const> = [[CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY,
                                     value BLOB NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS files (path TEXT PRIMARY KEY,
                                      size INTEGER NOT NULL,
                                      mtime_ns INTEGER,
                                      ctime_ns INTEGER,
                                      ino INTEGER NOT NULL,
                                      dev INTEGER NOT NULL,
                                      sha256 TEXT NOT NULL,
                                      data BLOB NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS tool (path TEXT PRIMARY KEY,
                                     size INTEGER NOT NULL,
                                     mtime_ns INTEGER,
                                      ctime_ns INTEGER,
                                     ino INTEGER NOT NULL,
                                     dev INTEGER NOT NULL,
                                     sha256 TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS scanned (path TEXT PRIMARY KEY,
                                        size INTEGER NOT NULL,
                                        mtime_ns INTEGER,
                                      ctime_ns INTEGER,
                                        ino INTEGER NOT NULL,
                                        dev INTEGER NOT NULL,
                                        sha256 TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS linked (path TEXT PRIMARY KEY,
                                       size INTEGER NOT NULL,
                                       mtime_ns INTEGER,
                                      ctime_ns INTEGER,
                                       ino INTEGER NOT NULL,
                                       dev INTEGER NOT NULL,
                                       sha256 TEXT NOT NULL,
                                       kind TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS linked_texts (sha256 TEXT NOT NULL,
                                             kind TEXT NOT NULL,
                                             PRIMARY KEY (sha256, kind)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS linked_found (sha256 TEXT NOT NULL,
                                             kind TEXT NOT NULL,
                                             ordinal INTEGER NOT NULL,
                                             line INTEGER NOT NULL,
                                             column INTEGER NOT NULL,
                                             form TEXT NOT NULL,
                                             text TEXT NOT NULL,
                                             target TEXT NOT NULL,
                                             own INTEGER NOT NULL,
                                             PRIMARY KEY (sha256, kind, ordinal)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS tool_discovery (
  path TEXT PRIMARY KEY, size INTEGER NOT NULL, mtime_ns INTEGER,
  ctime_ns INTEGER, ino INTEGER NOT NULL, dev INTEGER NOT NULL) WITHOUT ROWID]]

--- The statements of the records: `todos` to `type_violation_tests`.
local RECORDS <const> = [[CREATE TABLE IF NOT EXISTS todos (id INTEGER PRIMARY KEY,
                                      sha256 TEXT NOT NULL,
                                      line INTEGER NOT NULL,
                                      last INTEGER NOT NULL,
                                      text TEXT NOT NULL,
                                      UNIQUE (sha256, line))]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS todo_misses (sha256 TEXT NOT NULL,
                                            line INTEGER NOT NULL,
                                            spelling TEXT NOT NULL,
                                            PRIMARY KEY (sha256, line)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE VIRTUAL TABLE IF NOT EXISTS todos_fts
      USING fts5(text, content=todos, content_rowid=id)]] .. ";\n" ..
  [[CREATE TRIGGER IF NOT EXISTS todos_inserted AFTER INSERT ON todos BEGIN
      INSERT INTO todos_fts (rowid, text) VALUES (new.id, new.text);
    END]] .. ";\n" ..
  [[CREATE TRIGGER IF NOT EXISTS todos_deleted AFTER DELETE ON todos BEGIN
      INSERT INTO todos_fts (todos_fts, rowid, text) VALUES ('delete', old.id, old.text);
    END]] .. ";\n" ..
  [[CREATE TRIGGER IF NOT EXISTS todos_updated AFTER UPDATE ON todos BEGIN
      INSERT INTO todos_fts (todos_fts, rowid, text) VALUES ('delete', old.id, old.text);
      INSERT INTO todos_fts (rowid, text) VALUES (new.id, new.text);
    END]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS blames (path TEXT NOT NULL,
                                       line INTEGER NOT NULL,
                                       sha256 TEXT NOT NULL,
                                       head TEXT NOT NULL,
                                       commit_id TEXT NOT NULL,
                                       author_time INTEGER NOT NULL,
                                       summary TEXT NOT NULL,
                                       boundary INTEGER NOT NULL,
                                       PRIMARY KEY (path, line)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS zoneinfo (name TEXT PRIMARY KEY,
                                         data BLOB NOT NULL)]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS web_assets (name TEXT PRIMARY KEY,
                                           data BLOB NOT NULL,
                                           sha256 TEXT NOT NULL,
                                           sha384 TEXT NOT NULL,
                                           version TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS compiled (key TEXT PRIMARY KEY,
                                         tool TEXT NOT NULL,
                                         lua TEXT NOT NULL,
                                         bytecode BLOB NOT NULL,
                                         seen INTEGER NOT NULL,
                                         fact_wraps INTEGER NOT NULL DEFAULT 0,
                                         parameter_checks INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE INDEX IF NOT EXISTS compiled_by_checks ON compiled (key, seen, fact_wraps, parameter_checks)]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS deflated (source_hash TEXT NOT NULL,
                                         core TEXT NOT NULL,
                                         data BLOB NOT NULL,
                                         PRIMARY KEY (source_hash, core)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS lexed_code (source_hash TEXT NOT NULL,
                                           by TEXT NOT NULL,
                                           code_hash TEXT NOT NULL,
                                           requires TEXT NOT NULL,
                                           PRIMARY KEY (source_hash, by)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS kept_bytecode (key TEXT PRIMARY KEY NOT NULL,
                                              data BLOB NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS compressed (path TEXT NOT NULL,
                                           sha256 TEXT NOT NULL,
                                           rules TEXT NOT NULL,
                                           core TEXT NOT NULL,
                                           gzip BLOB,
                                           zstd BLOB,
                                           PRIMARY KEY (path, sha256, rules, core)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS typed_refs (key TEXT NOT NULL,
                                           ordinal INTEGER NOT NULL,
                                           module TEXT NOT NULL,
                                           member TEXT NOT NULL,
                                           line INTEGER NOT NULL,
                                           PRIMARY KEY (key, ordinal)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS stale_marks (key TEXT NOT NULL,
                                            ordinal INTEGER NOT NULL,
                                            stage TEXT NOT NULL,
                                            code TEXT NOT NULL,
                                            line INTEGER NOT NULL,
                                            count INTEGER NOT NULL,
                                            PRIMARY KEY (key, ordinal)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS plan (path TEXT PRIMARY KEY,
                                     key TEXT NOT NULL,
                                     graph TEXT NOT NULL,
                                     ordinal INTEGER NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS builds (run INTEGER PRIMARY KEY,
                                       ms INTEGER NOT NULL,
                                       files INTEGER NOT NULL,
                                       read INTEGER NOT NULL,
                                       compiled INTEGER NOT NULL,
                                       cached INTEGER NOT NULL,
                                       verdict TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS runs (path TEXT NOT NULL,
                                     test TEXT NOT NULL,
                                     passed INTEGER NOT NULL,
                                     message TEXT NOT NULL,
                                     ran_at_ns INTEGER NOT NULL,
                                     key TEXT NOT NULL,
                                     run_at_ns INTEGER NOT NULL,
                                     elapsed_ns INTEGER NOT NULL,
                                     PRIMARY KEY (path, test)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS failures (path TEXT NOT NULL,
                                         test TEXT NOT NULL,
                                         message TEXT NOT NULL,
                                         ran_at_ns INTEGER NOT NULL,
                                         key TEXT NOT NULL,
                                         run_at_ns INTEGER NOT NULL,
                                         PRIMARY KEY (path, test, ran_at_ns)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS verdicts (key TEXT PRIMARY KEY,
                                         passed INTEGER NOT NULL,
                                         run_at_ns INTEGER NOT NULL,
                                         seen INTEGER NOT NULL,
                                         elapsed_ns INTEGER NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  -- Records which program modules each passing test read, keyed by the test key without the program's modules
  -- ([`internal.build.test_key`]'s `observed_lookup`), along with when it passed and how long it took. A later run
  -- reuses this pass if those modules have not changed. `test` and `run_at_ns` identify its row in `hits_by_test`,
  -- which is kept as long as this row ([`internal.build.test_history`]'s `prune_history`).
  [[CREATE TABLE IF NOT EXISTS observed_passes (rest_key TEXT PRIMARY KEY,
                                                test TEXT NOT NULL,
                                                names TEXT NOT NULL,
                                                digest TEXT NOT NULL,
                                                run_at_ns INTEGER NOT NULL,
                                                elapsed_ns INTEGER NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS digests (path TEXT PRIMARY KEY,
                                        signature TEXT NOT NULL,
                                        sha256 TEXT NOT NULL) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS test_runs (ran_at_ns INTEGER NOT NULL
                                          PRIMARY KEY)]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS coverage_modules (ran_at_ns INTEGER NOT NULL,
                                                 path TEXT NOT NULL,
                                                 lines TEXT NOT NULL,
                                                 hit BLOB NOT NULL,
                                                 PRIMARY KEY (ran_at_ns, path))]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS hits_by_test (ran_at_ns INTEGER NOT NULL,
                                             test TEXT NOT NULL,
                                             hits TEXT NOT NULL,
                                             PRIMARY KEY (ran_at_ns, test))]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS type_violations (ran_at_ns INTEGER NOT NULL,
                                                kind TEXT NOT NULL,
                                                site TEXT NOT NULL,
                                                target TEXT NOT NULL,
                                                declared TEXT NOT NULL,
                                                actual TEXT NOT NULL,
                                                count INTEGER NOT NULL,
                                                test TEXT NOT NULL,
                                                PRIMARY KEY (kind, site, target, declared,
                                                             actual)) WITHOUT ROWID]] .. ";\n" ..
  [[CREATE TABLE IF NOT EXISTS type_violation_tests (test TEXT NOT NULL,
                                                     kind TEXT NOT NULL,
                                                     site TEXT NOT NULL,
                                                     target TEXT NOT NULL,
                                                     declared TEXT NOT NULL,
                                                     actual TEXT NOT NULL,
                                                     count INTEGER NOT NULL,
                                                     PRIMARY KEY (test, kind, site, target, declared,
                                                                  actual)) WITHOUT ROWID]]

--- The `coverage` view over `coverage_modules`, kept as its own statement after the table so opening the database
--- recreates it if its text changes, just like the `inputs` view.
local COVERAGE_VIEW <const> = [[CREATE VIEW IF NOT EXISTS coverage AS
  SELECT m.ran_at_ns AS ran_at_ns, m.path AS path, j.value AS line,
         CAST(substr(m.hit, j.key + 1, 1) AS INTEGER) AS hit
  FROM coverage_modules m, json_each('[' || replace(m.lines, ' ', ',') || ']') j]]

--- `files` is the staged tree, one row per file the build consumes,
--- holding the bytes exactly as they were on disk. A file gone from
--- the tree is a row gone from the table. A file written within the
--- last two seconds of being staged is recorded with a NULL modification
--- time, which no stat matches, not even the epoch a tool normalizing
--- times writes. The next run reads it again rather than trusting a
--- stat that a second write inside one timestamp tick could leave
--- unchanged: the rule zig's cache applies to its own inputs.
---
--- `tool` is what the tool itself is made of, fingerprinted the same
--- way but without the bytes: every source input to the embedded
--- binary, its standard library included, since `cosmic.*` resolves
--- from the binary rather than the tree. Test sources are staged in
--- `files` but excluded from `tool` ([`internal.build.identity.is_tool`]). A vendored tree is
--- a function of its `PIN` and the records under `patch/`, and is
--- never edited in place, so the pin and the records are its inputs
--- and the tree itself is not walked. Its hash is the boot hash, and
--- a self-tree command refuses a mismatch.
---
--- `tool_discovery` holds the input walk's directories and links, including
--- the root. Their metadata witnesses membership changes for read-only
--- freshness checks; it contributes nothing to a build or verdict identity.
---
--- `scanned` holds every other file the walk finds (such as a script, a README, or in cosmic's own tree everything
--- under `internal/ci/`). It is fingerprinted like `tool`, without the bytes, and read only to find TODOs (see
--- `todos`); the build does not consume it. A file larger than [`internal.build.work`]'s `scanned_limit` is left out
--- as data rather than text.
---
--- `linked` holds every non-Teal file whose links `cosmic fix` checks ([`internal.build.link_files.checked`]):
--- Markdown, Zig, and (in cosmic's own tree) C. Each row is fingerprinted like `tool`, along with its file kind, and
--- read to find its links. `linked_found` holds each link found by [`internal.build.link_files.found`], and
--- `linked_texts` holds each text read this way, whether or not it contains a link. Both are keyed by the text's hash
--- and kind (just as parse rows are keyed by their source hash) for the projection's link index
--- ([`internal.build.link_index`]). They hold the results of the code named in `meta`'s `links_by`, and are cleared
--- when other code stages.
---
--- `inputs` is a view of every module source the compiler and checker see. It combines each staged `.tl` or `.d.tl`
--- file (with the import path and kind given by its position) with every row of `derived` (test modules extracted
--- from doc guides, declarations generated from the syscall header, and the compiler inserted by a boot). A derived
--- row's `file` names its source file and `from_hash` holds that file's hash, so the row is stale exactly when its
--- file's row does not match, and derivation runs again only then. Tree sources are never copied; the view reads them
--- from `files`.
---
--- `parsed`, `requires` and `tests` hold one parse of one source, keyed by its content hash rather than its path.
--- Because a parse depends on the bytes alone, a rename costs nothing and a row can never be wrong. A row whose
--- source hash is not among the inputs is pruned, and every row is dropped when the analyzer changes. `test_inputs`
--- holds the `needs` derived from a test module's `policy` declaration ([`cosmic.test`]) during the same parse. It
--- stores one row per value listed in a field, `true` for a flag, and the declaring call's line, column, offset and
--- length under `place`. `links` holds each link in a source's comments ([`internal.cosmic.link_text`]) as written.
--- Targets are resolved only after every module is known, when a projection is written
--- ([`internal.build.link_index`]). `stubs` holds the stub of a source ([`internal.build.syntax_stub`]) and whether
--- it is declaration-only. A project's checker reads the stub in place of the module's source, and cosmic's own
--- projection carries these stubs for its standard library. Every source with a top-level `return` has a stub, though
--- only the standard library modules' stubs are read. A test has no stub. `globals` records the starting line and
--- column of each `global` declaration in a source (build.globals). A build refuses globals from these rows
--- ([`internal.build.plans`]'s `global_refusals`) without reading the source again. A guide's example uses its line
--- in the module extracted from the guide. `places` records the location of each declared type, field, method,
--- `function R.f` and enum value in a source ([`internal.build.syntax_places`]). Each row holds the dotted symbol
--- from the top of the module (`R`, `R.Inner`, `R.f`), its kind, the name's line, byte column and byte length, and
--- whether the place is `plain`. A place is `plain` when its line holds only ASCII and the protocol numbers earlier
--- lines the same way the lexer does, so its protocol character is its column minus one. `cosmic lsp` uses `places`
--- to find a declaration in another module ([`internal.build.lsp.source`]) without parsing the module, and without
--- reading the source text if the place is `plain`. A source derived from another file (`mapped`) has the rows named
--- by its `-- line` map at that file's mapped line (column 1, length 0), or no rows if it has no map. `members`
--- records the members of each type declared in a source ([`internal.build.syntax_members`]). It stores one row for
--- the type (`name` "") and one for each field, method, enum value and `function R.f`, under the same dotted symbol
--- as `places`, with its kind, where it is offered (`scope`) and its type as written. `cosmic lsp` uses `members` to
--- complete a module's members ([`internal.build.lsp.completion`]) without loading the checker's declarations for the
--- module. It is a separate table because neither neighbor can hold it: `places` records only where a name is
--- declared, and `docs` holds the documentation view (symbols are named as exported, types unreachable from exports
--- are omitted, and members lack the scope and kind that readers need).
---
--- `executable` holds the result of [`internal.build.coverage.syntax_lines.executable`] for one source, keyed by
--- content hash like `parsed` and written by the same parse ([`internal.build.syntax_derivation`]). A source parsed
--- here or taken from another checkout's parse is never parsed again for coverage. Because it shares the analyzer's
--- rule, an analyzer change drops the row with the rest of the parse. Coverage writes the row if a source has none.
--- `lines` stores every executable line number in ascending order, joined by single spaces (for example, "1 3 4 9"),
--- rather than one row per line, because a caller always wants the whole set at once.
---
--- `todos` holds every `TODO:` comment that [`lang.todo_scan`] finds in a staged file, keyed by the file's content
--- hash like `parsed`. Staging scans a file as it reads it, so an unchanged file costs nothing, and each row depends
--- only on the bytes and the scan rule. Changing the scan rule bumps [`internal.build.work`]'s `version`, as does
--- changing what [`internal.build.patch`]'s [`Patch.parse`] treats as a record, whose TODOs the rule reads
--- separately. Rows that no staged file hashes to are dropped at the end of staging. `todo_misses` holds every
--- comment that starts with a near miss of the `TODO:` spelling ([`lang.todo_scan.misses`]), keyed and dropped like
--- `todos`, so `cosmic todos` can report what it did not index and how to spell it. `todos_fts` indexes the text of
--- `todos` for `cosmic todos <words>` using FTS5 external-content mode. Because FTS5 requires a rowid, `todos` has an
--- `id` column while the other tables here are WITHOUT ROWID. Three triggers keep `todos_fts` in sync on every
--- insert, delete and update. `blames` caches what `git blame` reports for a TODO's first line. A row stays valid
--- while the file's hash and `HEAD` (`head`) are unchanged, or when commits between `head` and a later `HEAD` leave
--- the file untouched (which advances `head`). `cosmic todos` fills this table because a build does not run git.
---
--- Raw cores are build outputs under the build directory's `core`. They are never copied into this working database.
--- The compiler lives in `derived`, the only row there with no file behind it.
---
--- `zoneinfo` holds the IANA time zone database that the binary carries, one TZif file per zone name
--- (`vendor/tzdata`). [`cosmic.time`] falls back to it if the host has no zone files. Like the compiler, `zoneinfo`
--- has no staged file behind it. A boot reads the vendored tree, and a Teal-only rebuild copies the running binary's
--- rows back in. Unlike the tables around it, `zoneinfo` keeps a rowid. A WITHOUT ROWID table stores a row inside an
--- index page, where a zone file larger than about a kilobyte spills into overflow pages. Rows are only ever written
--- in name order, so the rowid never varies.
---
--- `web_assets` holds the browser-side files that [`cosmic.web`] serves under `/_web/` (`vendor/htmx`,
--- `vendor/htmx-ext-sse`). Each row holds the file's SHA-256, its SHA-384 as base64 (the value of an `integrity`
--- attribute), and its version, which a boot computes from the vendored bytes. Like `zoneinfo`, it has no staged file
--- behind it.
---
--- `compiled` holds one compile of one module, keyed by the module's key: the hash of its kind, its source, its
--- import closure's keys, and the tool. A module whose key has not changed is never compiled again. `plan` holds this
--- run's key and graph key for every module this run built, in build order. `tool` is the hash of the tool that made
--- a compile, and `seen` is the last run that used it. A compile made by another tool is dropped as soon as this tool
--- runs. A compile that no run has used in the last hundred runs (and ten more) is also dropped.
--- [`internal.build.importer`] writes `seen` only once it is ten runs old, because a row holds the Lua and the
--- bytecode. That way, an undone edit is still free and the cache stays bounded.
---
--- `deflated` holds the compressed text of a source, keyed by the source's SHA-256 and the core that compressed it.
--- [`internal.build.writer`] copies it into a projection instead of compressing every source on each write.
--- `lexed_code` holds the hash of a module's code text and its required modules, one per line
--- ([`internal.build.code_text`]), keyed by the source's SHA-256 (`seed <hash>` for a seed file) and the lexer key
--- ([`internal.build.code_hash`]'s `lexed_by`) of the tool that lexed it. [`internal.build.identity`] hashes these
--- rows into the tool's identities instead of lexing every module on each build. It keeps only rows for the running
--- tool's lexer key. `kept_bytecode` holds a compile's bytecode alone, as written by `string.dump`, keyed by the
--- compile's key. A projection's modules take their bytecode from this table.
---
--- `compressed` holds the gzip and zstd forms of a static file (NULL if not worth keeping), keyed by path, SHA-256,
--- the digest of the selection rules ([`cosmic.mime`]) and the core that compressed it. [`internal.build.writer`]
--- copies these into a projection's `payload` instead of compressing every file on each write. A file whose encoder
--- failed has no row, so it is retried. A pair missing from this checkout is taken from the shared cache
--- ([`internal.build.shared_compiles`]'s cache.db), and a pair made here is offered to it, so a fresh worktree or
--- clone compresses only what no sibling checkout has.
---
--- `typed_refs` records what a compile's checker found each record field used through (build.receivers). It is keyed
--- by the compile's key because a value's type depends on everything its module imports, and it is dropped with that
--- compile.
---
--- `stale_marks` records each marker in a module that holds more findings than its line has, as found by the compile
--- that checked the module against its markers ([`lang.ceilings`]). It is keyed and dropped like `typed_refs`. The
--- tree check reports them through `plan`.
---
--- `builds` holds one row per run: what was staged, read, compiled and taken from the cache, and how the run ended.
--- `ms` measures from the run's start to when the row is written, which differs by command. `cosmic test` and a boot
--- hold the rebuild lock and write the row after publishing the projection, so `ms` includes publication. Every other
--- build (a file run, `cosmic build`, `embed`, a lookup or `fix`) writes the row in the compile's commit transaction
--- ([`internal.build.writer`]'s `write_recorded`) so a run that removes the file after the locks are free cannot lose
--- it. For those builds, `ms` stops at that commit and excludes publication.
---
--- `runs` holds one row per test, keyed by the module and the test name, so a later run of the same test replaces its
--- row. `key` is the digest of the test's declared inputs ([`internal.build.declared_key`]), and the verdict depends
--- on it. `run_at_ns` is the `cosmic test` invocation whose coverage rows credit the verdict. `elapsed_ns` is how
--- long the test function itself took to run by [`cosmic.time`]'s monotonic clock (wall time, not CPU time). For a
--- test settled from a standing verdict, `elapsed_ns` is the elapsed time of the run that produced that verdict, so
--- `runs` always reports how long the test takes even when most tests are cached.
---
--- `failures` is the history `runs` does not keep: one row for each failure a run recorded, with its `runs` `key` and
--- `message`, keeping the newest `kept_failures` per test ([`internal.build.test_history`]'s `prune_history`). A failure
--- whose nonempty `key` matches a later pass is a flake: the same inputs gave both.
---
--- `verdicts` holds one row per key ever seen, with its verdict, the invocation that produced it, and `seen`, the
--- last run that relied on it. While a key stands and its verdict passed, the test does not run again, and undoing an
--- edit finds its old key again. A verdict that no run has relied on in the last ten runs ([`internal.build.test_history`]'s
--- `kept_runs`) is dropped, along with any `hits_by_test` rows that neither a verdict nor a row of `observed_passes`
--- names. `elapsed_ns` holds the duration of the run that reached this verdict, which `runs` reports for a test
--- settled from it.
---
--- `digests` holds the hash of each file that a sandboxed run's keys read ([`internal.build.declared_key`]), keyed by
--- absolute path along with its `lstat` metadata. These are declared inputs beyond what the stage hashes, including
--- the tree's tool and vendor/. If a later run gets the same `lstat` metadata, it does not read those files again. A
--- sandboxed run that reads any of these files writes the ones it checked. A whole-tree run replaces the rest, so a
--- file no test declares anymore is dropped.
---
--- `test_runs`, `coverage_modules` and `hits_by_test` keep real history instead: one snapshot per `cosmic test`
--- invocation, except when all tests stood and the newest snapshot already holds what the run would write. Each run
--- is identified by its start time in nanoseconds (`ran_at_ns`), the same convention `runs.ran_at_ns` uses. This
--- database never ships, but its growth is still bounded. [`internal.build.test_history`]'s `prune_history` runs in the same
--- transaction as every write here. It limits `coverage_modules` to the newest `kept_snapshots` runs, `hits_by_test`
--- to what a standing verdict or a row of `observed_passes` still credits, and `test_runs` to what either of those
--- still references.
---
--- `test_runs` holds one row per snapshot, so a run's `ran_at_ns` can be confirmed to exist, listed, or joined
--- against without inspecting `coverage`.
---
--- `coverage` is a view with one row per executable line of each module per run. It expands `coverage_modules`, which
--- stores one row per module with its lines and a "1" or "0" hit flag for each. Writing one row per line for every
--- run would take most of the time of a single-test run. A run's total is
--- `COUNT(*) GROUP BY path WHERE ran_at_ns = ?`, and its hit count adds `AND hit = 1`. You can query a specific
--- never-hit line in a specific run directly rather than only counting lines. Each new run adds rows instead of
--- replacing the previous run's rows, so a file's coverage trend over the kept window of runs is a plain query.
---
--- `hits_by_test` records what `coverage` cannot: which lines a given test hit in a given run. It holds one row per
--- test per run. Its `hits` column stores every line the test hit in the format [`internal.build.test_hits`]'s `take`
--- writes (the same format shared verdicts use): each module's lines beside the text they are numbered in (for a pure
--- store's import, by instruction, which the run that stands on them places). Storing one row per line hit would
--- produce millions of rows per run, and writing them and deleting the previous run's rows would take most of a full
--- run's time.
---
--- `type_violations` holds what the last `cosmic test --check-types` run reported ([`internal.build.test_settle`]'s
--- `keep_violations`), replacing the previous run's rows. It has one row per distinct violation, recording where it
--- occurred and the first test that hit it. `type_violation_tests` holds one row per test that hit each violation,
--- along with the count, so the tests that hit any violation can be counted.
---
--- The statements for `derived`, `inputs` and the tables a parse fills come from [`lang.analysis_schema`], which this
--- module places between the stage's statements and the records' statements. This keeps the shape of a parse's rows
--- separate from the rest of this module, which is not in the identity of the code that compiles
--- ([`internal.build.code_identity`]).
local schema Database = STAGE .. ";\n" .. analysis_schema.Analysis.ddl .. ";\n" .. RECORDS .. ";\n" .. COVERAGE_VIEW

local record work_schema
  --- The schema of the working database: [`work_schema.statements`] joined.
  type Database = Database
  --- The statements that create the database, in order: the stage statements as one, each analysis statement (the
  --- `inputs` view is on its own and recreated on open if its text changed), the record statements as one, and the
  --- `coverage` view on its own for the same reason. They use `IF NOT EXISTS` because the file is reopened across
  --- runs rather than built fresh every time.
  mut statements: mut {string}
end

work_schema.statements = { STAGE }
for _, statement in ipairs(analysis_schema.statements) do
  work_schema.statements[#work_schema.statements + 1] = statement
end
work_schema.statements[#work_schema.statements + 1] = RECORDS
work_schema.statements[#work_schema.statements + 1] = COVERAGE_VIEW

return work_schema
