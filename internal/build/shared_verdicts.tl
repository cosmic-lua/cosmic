--- The passing test verdicts shared by every checkout of a tree: a SQLite database under the cosmic cache directory,
--- beside the database each checkout keeps in `build.db`. The file is `verdicts/verdicts.db` by default, or the
--- absolute path named by `COSMIC_VERDICT_CACHE`; `0` turns the cache off.
---
--- A sandboxed run's verdicts are shared. Its key is the digest of everything the test was given
--- ([`internal.build.declared_key`]) and does not include the tree's location. A verdict from one checkout therefore
--- applies to another with the same content, and a fresh worktree runs only what no sibling has already run. An
--- unsandboxed run's verdicts are keyed the same way, except they include the tree's location and use their own
--- runtime. They are shared only through a file named by `COSMIC_VERDICT_CACHE` (`chosen`), and therefore only with a
--- checkout at the same path.
---
--- The cache is a plain map from key to verdict. Matching the key is the whole check, so a row holds no evidence of
--- what the run read. Each row holds the test it belongs to, the lines it hit (the coverage credited to the test),
--- how long it took, and the key parts included in its key (the runtime's digest, the harness's epoch, ...). Nothing
--- looks up a verdict by those parts; they report what a cache holds (`held`), as `cosmic test --census` does.
---
--- Many runs share the file at once. It uses WAL mode, so a reader never waits on a writer. A run reads the cache one
--- statement at a time and writes its updates in one short transaction as it ends. The file is bounded: a row not
--- relied on for `kept_ns` is dropped, and past `kept_rows` rows, the least recently relied-on rows are dropped
--- first. A failing run for a key removes that key's row, and a checkout that holds its own verdict for a key never
--- uses another's instead. A cache that cannot be opened, read, or written (for example, corrupt or holding this
--- format's table in another shape) is reported and skipped: it never fails a run.

local compress = require("internal.cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local raw_text = require("internal.cosmic.text")
local bind = require("internal.build.bind")
local plural = require("lang.plural")
local shared_sqlite = require("internal.build.shared_sqlite")
local cache_formats = require("internal.build.cache_formats")

--- A table of the cache and the column it is keyed by.
local record Bound
  name: string
  key: string
end

local record shared_verdicts
  --- An open cache.
  record Cache
    db: Sqlite.Handle
    path: string
  end

  --- A passing verdict's coverage and duration.
  record Found
    --- The verdict's hits as stored in the row: one line per module, with each line or run of lines encoded by its
    --- first line's distance from the line before it (`packed`). A run relies on thousands of rows that repeat most
    --- of their lines, so the reader recognizes a line it has already seen from this text and decodes only lines it
    --- has not seen ([`internal.build.test_hits`]'s `decode_hits`).
    kept: string
    elapsed_ns: integer
  end

  --- One passing verdict a run reached, to keep.
  record Kept
    key: string
    test: string
    --- The verdict's hits, as parts to join, with each module's line packed by [`shared_verdicts.packed_line`].
    packed: {string}
    elapsed_ns: integer
  end

  --- The program modules that a test running the program read when it last passed, either to save or already stored.
  record Read
    --- Its key with the program's modules left out ([`internal.build.test_key`]'s `observed_lookup`).
    rest_key: string
    --- The modules' names, a line each, and the digest of what the program held of them.
    names: string
    digest: string
    --- The key of the verdict it passed under.
    verdict: string
  end

  --- How many rows the cache holds, and how many of them are of the
  --- tests a run looked up (`census`).
  record Census
    mut rows: integer
    mut of_tests: integer
  end

  --- How many rows the cache holds under one set of key parts from `named` (`parts` is "" for rows saved by a run
  --- that named no parts).
  record Held
    parts: string
    rows: integer
  end

  --- What a run owes the cache when it ends.
  record Owed
    --- The key parts held by the run's keys (`named`): those present in every key, plus the system, compiler, and
    --- program parts present only in some keys. The run stamps them on each row it saves, and on
    --- each row it relies on that names no parts. Nil if there are no parts.
    mut parts?: string
    kept: mut {Kept}
    --- Keys the run relied on, whose rows stay longer as a result.
    used: mut {string}
    --- Keys the run failed under, whose rows are removed.
    failed: mut {string}
    --- Modules read by passing tests that ran the program (`reads`), and the `rest_key` of each test that did not
    --- pass or whose reads are unknown (`unread`), whose row is removed.
    mut reads?: mut {Read}
    mut unread?: mut {string}
  end
end

--- The variable that moves the cache, or turns it off with `0`.
local variable <const>: Env.Name = "COSMIC_VERDICT_CACHE"

--- Maximum number of rows the cache keeps. A whole run stamps every row it relied on or wrote with one timestamp, and
--- `settle` keeps the newest rows by that timestamp. The bound must therefore hold all of one leg's run: the native
--- suite's 8554 rows (run 41688461540) and, on a leg that runs the portable suite in the same file, the 4189 rows
--- under the portable run's keys (about 12800 in total). At 8192, `settle` drops about 360 of the native suite's rows
--- at random and every portable row from an older run. Two and a half times that leaves room for a growing suite and
--- for rows whose keys moved; newest-first eviction drops those before any row this run used. CI keeps only the rows
--- a run used (`verdicts-trim`), so its saved file holds one run: about 8600 rows on aarch64 and macOS, 12800 on
--- alpine, and about 17000 on a full linux-x86_64 leg (which runs the portable suite). Each row is about 3.8 KB live,
--- so a full file is 125 to 150 MB. Nothing trims a local file except age and this bound;
--- `cosmic cache trim verdicts PATH` trims a file to the rows a run used.
local kept_rows <const> = 32768

--- Maximum number of rows kept in a checked run's verdict file ([`shared_verdicts.rows_kept`]): about twice the suite
--- (about 8600 tests), because a key that moves leaves its old row until trimming. The checked suite runs alone in
--- its file, so it needs no more. Only a file name ending in `-checked.db`, or `narrowing.db`, uses this bound.
--- ci.yml's checked jobs save `checked.db`, which trimming limits to the rows its run used and which uses the
--- ordinary bound.
local kept_checked_rows <const> = 16384

--- How long a row no run relies on is kept.
local kept_ns <const> = shared_sqlite.KEPT_NS

--- The table for rows keyed by their declared key alone: `declared_v1`. A later format uses its own table, so a
--- binary using that format never empties `declared_v1` when sharing the file. Likewise, this format does not empty
--- the tables shared by observation-keyed runs (`prepare`).
local declared <const> = cache_formats.declared

--- The table recording which program modules each test that runs the program read: `observed_v1`. Each row names the
--- verdict it was reached with and is stamped as relied on whenever that verdict is, so both rows are kept and
--- dropped together.
local observed <const> = cache_formats.observed

local text = bind.text
local packed_text = raw_text.packed

--- Returns the path to the verdict cache: `COSMIC_VERDICT_CACHE` if it names a path, or otherwise a file in
--- `Fs.cache_dir("verdicts")` (created if missing). That file is `verdicts.db`, or `verdicts-checked.db` for a
--- `checked` run (`cosmic test --check-types`), so the rows of the two modes share no bound. Returns nil and "" if
--- `COSMIC_VERDICT_CACHE` is `0`, or nil and an error message if there is nowhere to keep the cache.
function shared_verdicts.location(environment?: {string:string}, checked?: boolean): string?, string
  return shared_sqlite.location(variable, "verdicts", if checked == true then "verdicts-checked.db" else "verdicts.db" end,
    environment)
end

--- Returns the number of rows the file at `path` keeps. The bound is smaller for a checked run's verdicts
--- (`*-checked.db` or `narrowing.db`), which holds one suite.
---
--- The bound is applied where tests run, in `settle`. CI's `verdicts-trim`, which the pinned driver runs, applies no
--- row bound and cuts rows by age alone. The narrowing file that a passing run saves therefore holds the rows that
--- cut leaves, at most one per test. A failed run's file holds all the rows a share restored, and the next run's
--- `settle` brings it back to the bound.
function shared_verdicts.rows_kept(path: string): integer
  if path:match("%-checked%.db$") ~= nil or path:match("/narrowing%.db$") ~= nil then
    return kept_checked_rows
  end
  return kept_rows
end

--- Returns true if `COSMIC_VERDICT_CACHE` names a file in `environment` (or in this process's environment): set,
--- neither empty nor `0`. An unsandboxed run shares verdicts only when this is true ([`internal.build.test`]), never
--- through the default file shared by every checkout, because nothing holds its workers to what its keys trust.
function shared_verdicts.chosen(environment?: {string:string}): boolean
  local value = shared_sqlite.setting(variable, environment)
  return value ~= "" and value ~= "0"
end

local schema <const> = cache_formats.verdicts

--- Packs one module's hit line `whole` into the format stored in a row ([`internal.build.test_hits`]'s `row_line`).
---
--- `whole` has the module path and the name of the text its lines are numbered in, a tab, and then the hit lines in
--- ascending order separated by commas, with each run of adjacent lines written as its first line, `+`, and how many
--- follow. Returns the line with everything before the tab unchanged and each line (or run start) replaced by its
--- distance from the previous line, keeping the `+` runs. Most hits are runs of lines, so the distances are small and
--- few.
---
--- Only a binary with this module's code reads rows it packs, because every verdict's key includes that code
--- ([`internal.build.test_key`]'s `key_code`). A binary that spells every line separately reaches none of these rows.
--- The runner packs each line once per run using the core implementation ([`internal.cosmic.text`]'s `packed`),
--- because the runner is serial and a pattern rewrite of every row takes 4.9 s in a full run (0.7 s in C).
function shared_verdicts.packed_line(whole: string): string
  return packed_text(whole)
end

--- Returns true if `db`'s table of this format has its `parts` column (which a file created by a binary without it
--- lacks), or nil and an error message on failure.
local function has_parts(db: Sqlite.Handle): boolean?, string
  local rows, trouble = db:rows("SELECT 1 FROM pragma_table_info('" ..
      declared .. "') WHERE name = 'parts'")
  if rows == nil then
    return nil, shared_sqlite.unsettled("read the columns of " .. declared, trouble)
  end
  return #rows > 0, ""
end

--- Creates this format's tables if the file lacks one, or adds the `parts` column to a table that lacks it, in one
--- transaction. A file that already has them all is only read. A binary without the `parts` column may share the
--- file: its rows name no parts until a run that names them stands on a row (`settle`). Tables shared by
--- observation-keyed runs (`verdicts_v<n>`) are left unchanged: a binary of that format still writes its own tables
--- and ages its rows out, and this format never reads them.
local function prepare(db: Sqlite.Handle): boolean, string
  local rows, trouble = db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN ('" .. declared ..
      "', '" .. observed .. "')")
  if rows == nil then return false, shared_sqlite.unsettled("list the tables", trouble) end
  if #rows > 1 then
    local named, named_trouble = has_parts(db)
    if named == nil then return false, named_trouble end
    if named then return true, "" end
  end
  return shared_sqlite.transact(db, function(): boolean, string
    for _, statement in ipairs(schema) do
      local ok, statement_trouble = db:exec(statement)
      if not ok then return false, shared_sqlite.unsettled("make the tables", statement_trouble) end
    end
    -- Another run may have added it since the check above.
    local named, named_trouble = has_parts(db)
    if named == nil then return false, named_trouble end
    if named then return true, "" end
    local done, done_why = db:exec("ALTER TABLE " .. declared .. " ADD COLUMN parts TEXT NOT NULL DEFAULT ''")
    if not done then return false, shared_sqlite.unsettled("add the parts column", done_why) end
    return true, ""
  end)
end

--- Opens the cache at `path` in write-ahead mode ([`shared_sqlite.open`]), creating the file and its directory if
--- missing.
function shared_verdicts.open(path: string): shared_verdicts.Cache?, string
  local made, made_trouble = Fs.mkdirs(Fs.dirname(path))
  if not made then return nil, tostring(made_trouble) end
  local db, trouble = shared_sqlite.open(path, prepare)
  if db == nil then return nil, trouble end
  return { db = db, path = path }, ""
end

function shared_verdicts.close(cache: shared_verdicts.Cache)
  local _, _ = cache.db:close()
end

--- Returns the coverage and duration of the passing verdict under the declared `key`
--- ([`internal.build.declared_key`]), or nil if missing (and an error message if the query fails). The key is the
--- whole check.
function shared_verdicts.declared(cache: shared_verdicts.Cache,
                                  key: string): shared_verdicts.Found?, string
  local rows, trouble = cache.db:rows(
    "SELECT CAST(inflate(hits) AS TEXT), elapsed_ns FROM " .. declared .. " WHERE key = ?1",
    { text(key) })
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  return { kept = row:text(1),
    elapsed_ns = row:integer(2) }, ""
end

--- Returns what the test for `rest_key` read of the program's modules when it last passed, or nil if missing (and an
--- error message if the query fails).
function shared_verdicts.read_of(cache: shared_verdicts.Cache, rest_key: string): shared_verdicts.Read?, string
  local rows, trouble = cache.db:rows(
    "SELECT CAST(inflate(names) AS TEXT), digest, verdict FROM " .. observed .. " WHERE rest_key = ?1",
    { text(rest_key) })
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  return { rest_key = rest_key, names = row:text(1), digest = row:text(2), verdict = row:text(3) }, ""
end

--- Returns true if the cache holds any record of what a test read of the program's modules ([`read_of`]), or if the
--- query fails.
function shared_verdicts.holds_reads(cache: shared_verdicts.Cache): boolean
  local rows, _ = cache.db:rows("SELECT 1 FROM " .. observed .. " LIMIT 1")
  return rows == nil or #rows > 0
end

--- Returns the total number of rows in the cache and how many belong to a test in `tests` (each `"path name"`), or
--- nil and an error message on failure. When none of a run's lookups find a verdict, this shows whether the cache is
--- empty or holds those tests under keys the run does not reach (a changed host, runtime or harness), which
--- `unmatched` reports.
function shared_verdicts.census(cache: shared_verdicts.Cache,
                                tests: {string:boolean}): shared_verdicts.Census?, string
  local rows, trouble = cache.db:rows(
    "SELECT test, COUNT(*) FROM " .. declared .. " GROUP BY test")
  if rows == nil then return nil, tostring(trouble) end
  local out: shared_verdicts.Census = { rows = 0, of_tests = 0 }
  for _, row in ipairs(rows) do
    local count = row:integer(2)
    out.rows = out.rows + count
    if tests[row:text(1)] == true then out.of_tests = out.of_tests + count end
  end
  return out, ""
end

--- Formats `parts` (the digests a run's keys hold) as "name digest, name digest". Each entry in `parts` is a name and
--- a digest, in order. Every key holds some parts (such as the runtime and harness), while only keys of modules given
--- them hold others (such as the system, compiler and program).
function shared_verdicts.named(parts: {{string}}): string
  local named: mut {string} = {}
  for _, part in ipairs(parts) do
    local name, digest = part[1], part[2]
    if name == nil or digest == nil then
      error("shared_verdicts: a part is a name and a digest, in order", 2)
    end
    named[#named + 1] = name .. " " .. digest
  end
  return table.concat(named, ", ")
end

--- Returns the key-parts line printed by `cosmic test --census` when no `unmatched` line is printed, formatting
--- `parts` (the digests the run's keys hold) with `named`.
function shared_verdicts.key_parts(parts: {{string}}): string
  return "test: key parts: " .. shared_verdicts.named(parts)
end

--- Returns the row count for each set of key parts named in the cache, largest count first, or nil and an error
--- message on failure. Used by `cosmic test --census` to report what the cache held before the run stood on or kept
--- any rows.
function shared_verdicts.held(cache: shared_verdicts.Cache): {shared_verdicts.Held}?, string
  local rows, trouble = cache.db:rows("SELECT parts, COUNT(*) FROM " ..
      declared .. " GROUP BY parts ORDER BY COUNT(*) DESC, parts")
  if rows == nil then return nil, tostring(trouble) end
  local out: mut {shared_verdicts.Held} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { parts = row:text(1), rows = row:integer(2) }
  end
  return out, ""
end

--- Returns the census line for `cosmic test --census` from `held`, listing each set of key parts and its row count
--- separated by "; ", or reporting no rows. This shows whether the run's own parts were among those restored.
--- For example:
---
---     test: census: 1994 rows under host kernel X, ..., harness e1-00000000-t60000; 3 rows under no parts named
---     test: census: no rows
function shared_verdicts.census_line(held: {shared_verdicts.Held}): string
  if #held == 0 then return "test: census: no rows" end
  local groups: mut {string} = {}
  for _, group in ipairs(held) do
    groups[#groups + 1] = string.format("%d %s under %s", group.rows,
      plural.noun(group.rows, "row"),
      if group.parts ~= "" then group.parts else "no parts named" end)
  end
  return "test: census: " .. table.concat(groups, "; ")
end

--- Returns the line a run prints when it looks up `looked` tests in the cache at `path` and no verdict stands, though
--- the cache holds rows (`census`). The line includes `parts`, the digests every key of the run holds (`named`), so
--- two runs' lines show which digest changed. Returns nil if no tests were looked up or the cache holds no rows.
function shared_verdicts.unmatched(path: string, looked: integer,
                                   census: shared_verdicts.Census,
                                   parts: {{string}}): string?
  if looked == 0 or census.rows == 0 then return nil end
  local why = if census.of_tests > 0 then "none under the keys this run reached" else
    "no other run reached them" end
  return string.format("test: shared verdicts: none of %s looked up stood, " ..
      "though %s holds %s, %d of them of those tests: %s (%s)",
    plural.count(looked, "test"), path, plural.count(census.rows, "row"), census.of_tests,
    why, shared_verdicts.named(parts))
end

--- Deflate level for a row's hits: the fastest level. Packed hit text is one small distance per line, mostly `1`. The
--- default level (6) takes about 1.5 ms per row to deflate, which dominates `settle` (about 6 s for a warm
--- `cosmic test --all build` with 3200 rows, and 20 s serially for a full run). Level 1 takes a sixth of that time
--- and writes about a fifth more bytes. Any level reads back through SQL's `inflate`.
local hits_level <const> = 1

--- Raw-deflates `data` at [`hits_level`] using the core codec, or returns nil and an error message if the codec
--- fails. Uses the raw binding because the harness reaches the host through raw bindings
--- (internal/build/harness_epoch.tl's `library`), and cosmic.compress would pull in its stream library.
local function deflate(data: string): string?, string
  local made, trouble = compress.deflater("raw", hits_level)
  if made == nil then return nil, tostring(trouble) end
  local stream <close> = made
  local head, update_trouble = stream:update(data)
  if head == nil then return nil, tostring(update_trouble) end
  local tail, finish_trouble = stream:finish()
  if tail == nil then return nil, tostring(finish_trouble) end
  return head .. tail, ""
end

--- Writes what a run owes the cache at `now_ns` and drops what it does not keep, in one transaction. `origin` names
--- the checkout writing each row, and `owed.parts` gives its key parts. A row that was stood on and names no parts is
--- stamped with `owed.parts` too, because a key reached again holds the same parts.
function shared_verdicts.settle(cache: shared_verdicts.Cache, origin: string,
                                owed: shared_verdicts.Owed, now_ns: integer): boolean, string
  local db = cache.db
  local parts = owed.parts or ""
  return shared_sqlite.transact(db, function(): boolean, string
    for _, key in ipairs(owed.failed) do
      local ok, trouble = db:run("DELETE FROM " .. declared .. " WHERE key = ?1", { text(key) })
      if not ok then return false, shared_sqlite.unsettled("forget a failure", trouble) end
    end
    for _, kept in ipairs(owed.kept) do
      local deflated, deflate_trouble = deflate(table.concat(kept.packed))
      if deflated == nil then return false, deflate_trouble end
      local ok, trouble = db:run(
        "INSERT OR REPLACE INTO " .. declared .. " (key, test, hits, elapsed_ns, used_ns, " ..
          "origin, parts) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        { text(kept.key), text(kept.test), { blob = deflated },
          { integer = kept.elapsed_ns }, { integer = now_ns }, text(origin), text(parts) })
      if not ok then return false, shared_sqlite.unsettled("keep a verdict", trouble) end
    end
    for _, key in ipairs(owed.used) do
      local ok, trouble = db:run("UPDATE " .. declared .. " SET used_ns = ?1, " ..
          "parts = CASE WHEN parts = '' THEN ?3 ELSE parts END WHERE key = ?2",
        { { integer = now_ns }, text(key), text(parts) })
      if not ok then return false, shared_sqlite.unsettled("date a verdict", trouble) end
      local dated, date_trouble = db:run("UPDATE " .. observed .. " SET used_ns = ?1 WHERE verdict = ?2",
        { { integer = now_ns }, text(key) })
      if not dated then
        return false, shared_sqlite.unsettled("date a verdict's reads", date_trouble)
      end
    end
    for _, rest_key in ipairs(owed.unread or {}) do
      local ok, trouble = db:run("DELETE FROM " .. observed .. " WHERE rest_key = ?1", { text(rest_key) })
      if not ok then return false, shared_sqlite.unsettled("forget reads", trouble) end
    end
    for _, read in ipairs(owed.reads or {}) do
      local names, deflate_trouble = deflate(read.names)
      if names == nil then return false, deflate_trouble end
      local ok, trouble = db:run("INSERT OR REPLACE INTO " .. observed ..
          " (rest_key, names, digest, verdict, used_ns) VALUES (?1, ?2, ?3, ?4, ?5)",
        { text(read.rest_key), { blob = names }, text(read.digest), text(read.verdict), { integer = now_ns } })
      if not ok then return false, shared_sqlite.unsettled("keep reads", trouble) end
    end
    local bounds: {Bound} = { { name = declared, key = "key" }, { name = observed, key = "rest_key" } }
    for _, bound in ipairs(bounds) do
      local name, key = bound.name, bound.key
      local aged, age_trouble = db:run("DELETE FROM " .. name .. " WHERE used_ns < ?1",
        { { integer = now_ns - kept_ns } })
      if not aged then
        return false, shared_sqlite.unsettled("drop old rows of " .. name, age_trouble)
      end
      local bounded, bound_trouble = db:run("DELETE FROM " .. name ..
          " WHERE " .. key .. " IN (SELECT " .. key .. " FROM " .. name .. " " ..
          "ORDER BY used_ns DESC LIMIT -1 OFFSET " .. tostring(shared_verdicts.rows_kept(cache.path)) .. ")")
      if not bounded then return false, shared_sqlite.unsettled("bound " .. name, bound_trouble) end
    end
    return true, ""
  end)
end

return shared_verdicts
