--- The passing test verdicts every checkout of a tree shares: a SQLite
--- database under the cosmic cache directory, beside the one each
--- checkout keeps in `build.db`. The file is `verdicts/verdicts.db` by
--- default, or the absolute path `COSMIC_VERDICT_CACHE` names; `0` turns
--- the cache off. A sandboxed run's verdicts are shared. Its key is the
--- digest of everything its test was given ([`internal.build.declared_key`]) and
--- names nothing of where the tree is, so a verdict one checkout reached
--- stands in another of the same content, and a fresh worktree runs
--- only what no sibling has run already. An unsandboxed run's verdicts,
--- keyed the same way but for where the tree is and under a runtime of
--- their own, are shared only through a file `COSMIC_VERDICT_CACHE`
--- names (`chosen`), and so only with a checkout at the same path.
---
--- The cache is a plain map from key to verdict. The key reached is the
--- whole check, so a row holds no evidence of what the run read. It
--- holds the test it is of, the lines it hit (the coverage the test is
--- credited), how long it took, and the key parts its key holds (the
--- runtime's digest, the harness's epoch, ...). Nothing looks a verdict
--- up by the parts; they say what a cache holds (`held`), as `cosmic
--- test --census` does.
---
--- Many runs share the file at once. It is in WAL mode, so a reader
--- never waits on a writer; a run reads it a statement at a time and
--- writes what it owes it in one short transaction as it ends. The file
--- is bounded: a row no run has relied on for `kept_ns` goes, and past
--- `kept_rows` rows, the least lately relied on go first. A failing run
--- of a key takes the key's row out, and a checkout that holds a verdict
--- of its own under a key never takes another's for it. A cache that
--- cannot be opened, read or written (corrupt, or holding this format's
--- table in another shape) is reported and done without: it never fails
--- a run.

local compress = require("internal.cosmic.compress")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local raw_text = require("internal.cosmic.text")
local bind = require("internal.build.bind")
local plural = require("internal.build.plural")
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
    --- Its hits as the row keeps them, a line a module, each of its lines or runs of lines by its first's distance
    --- from the line before (`packed`). A run stands on thousands of rows that repeat most of their lines, so the
    --- reader knows a line it has met by this text, and reads only one it has not ([`internal.build.test_hits`]'s `decode_kept`).
    kept: string
    elapsed_ns: integer
  end

  --- One passing verdict a run reached, to keep.
  record Kept
    key: string
    test: string
    --- Its hits, each module's line as [`shared_verdicts.packed_line`] packs it, in parts to join.
    packed: {string}
    elapsed_ns: integer
  end

  --- What a test that runs the program read of the program's modules when it last passed, to keep or as kept.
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

  --- How many rows the cache holds under one set of key parts, as
  --- `named` says them ("" for rows kept by a run that named none).
  record Held
    parts: string
    rows: integer
  end

  --- The identity and rest of a host a row's `parts` name ([`host_of`]);
  --- nil for each a row does not name.
  record NamedHost
    identity?: string
    rest?: string
  end

  --- What a run owes the cache when it ends.
  record Owed
    --- The key parts the run's keys hold (`named`): those every key
    --- holds, and the system, compiler and program that only some do.
    --- Each row it keeps, or stands on unnamed, is stamped with them;
    --- nil for none.
    mut parts?: string
    kept: mut {Kept}
    --- Keys the run relied on, which stay the longer for it.
    used: mut {string}
    --- Keys the run failed under, whose rows go.
    failed: mut {string}
    --- The digest of the bytes of each closure store the run keyed a
    --- test by, by the store's address ([`internal.build.closure_store`]'s
    --- `address`): kept, or stamped as relied on, so a checkout without
    --- the store keys its tests without writing it ([`store_digest`]).
    stores?: mut {string:string}
    --- What the tests that ran the program and passed read, and the `rest_key` of each that did not pass or whose
    --- reads are not known, whose row goes.
    mut reads?: mut {Read}
    mut unread?: mut {string}
  end
end

--- The variable that moves the cache, or turns it off with `0`.
local variable <const>: Env.Name = "COSMIC_VERDICT_CACHE"

--- How many rows the cache keeps. A whole run stamps every row it stood on
--- or wrote with one time, and `settle` keeps the newest by that time, so
--- the bound must hold all of one leg's run: the native suite's 8554 rows
--- (run 41688461540) and, on a leg that runs the portable suite in the same
--- file, the 4189 rows it stands on under the portable run's keys, some
--- 12800 in all. Under 8192 `settle` dropped about 360 of the native suite's
--- rows at random and every portable row of an older run. Two and a half
--- times that is left for a suite that grows and for the rows of keys that
--- moved, which the newest-first order drops before any this run used (CI
--- keeps only the rows a run used, `verdicts-trim`, so the file it saves
--- is the run's: some 8600 rows on aarch64 and macOS, 12800 on alpine and,
--- on a whole leg, some 17000 on linux-x86_64, which runs the
--- portable suite. A row is some 3.8 KB live, so a full file is 125 to
--- 150 MB. Nothing trims a local file but age and this bound;
--- `cosmic cache trim verdicts PATH` cuts one to the rows a run used).
local kept_rows <const> = 32768

--- How many rows a file of a checked run's verdicts keeps ([`shared_verdicts.rows_kept`]): about
--- twice the suite, which has some 8600 tests, since a key that moves leaves its old row until
--- the trim. The checked suite runs alone in its file, so it needs no more. Only a name ending
--- `-checked.db`, or `narrowing.db`, gets it: ci.yml's checked jobs save `checked.db`, which
--- the trim keeps to the rows its run used and which takes the ordinary bound.
local kept_checked_rows <const> = 16384

--- How long a row no run relies on is kept.
local kept_ns <const> = shared_sqlite.KEPT_NS

--- The table rows are in, by their declared key alone: `declared_v1`.
--- A later format keeps a table of its own, so a binary of it sharing
--- the file never empties this one's; nor does this one empty the
--- tables observation-keyed runs shared (`prepare`).
local declared <const> = cache_formats.declared

--- The table of what each closure store's bytes digest to, by its
--- address: `stores_v1`. An address digests everything a store's bytes
--- follow from -- its rows, the code that writes it and the runtime that
--- runs that code ([`internal.build.test_key`]'s `address_stores`) -- so one address
--- names one store's bytes wherever it is written, and a checkout can
--- key a test by a store it has not written. Bounded as `declared` is.
local stores <const> = cache_formats.stores

--- The table of what each test that runs the program read of its modules: `observed_v1`. A row names the verdict it
--- was reached with, and is stamped as relied on whenever that is, so the two are kept and dropped together.
local observed <const> = cache_formats.observed

local text = bind.text
local packed_text = raw_text.packed

--- Where the cache is: `COSMIC_VERDICT_CACHE` when it names a path,
--- else `verdicts.db` in `Fs.cache_dir("verdicts")`, made if missing, or
--- `verdicts-checked.db` beside it for a `checked` run (`cosmic test
--- --check-types`), so that the rows of the two modes share no bound.
--- Nil and "" when the variable is `0`, or nil and why when there is
--- nowhere to keep it.
function shared_verdicts.location(environment?: {string:string}, checked?: boolean): string?, string
  return shared_sqlite.location(variable, "verdicts", if checked == true then "verdicts-checked.db" else "verdicts.db" end,
    environment)
end

--- How many rows the file at `path` keeps: fewer for the file of a checked run's verdicts, which
--- is named `*-checked.db` or `narrowing.db` and holds one suite. The bound is kept where tests run (`settle`); CI's
--- `verdicts-trim`, which the pinned driver runs, applies none (it cuts rows by age alone), so the
--- narrowing file a passing run saves is those rows, at most one per test; a failed run's holds
--- all a share restored, which the next run's `settle` brings back to the bound.
function shared_verdicts.rows_kept(path: string): integer
  if path:match("%-checked%.db$") ~= nil or path:match("/narrowing%.db$") ~= nil then
    return kept_checked_rows
  end
  return kept_rows
end

--- Whether `COSMIC_VERDICT_CACHE` names a file, in `environment` or
--- this process's own: set, and neither empty nor `0`. An unsandboxed
--- run shares only then ([`internal.build.test`]), never through the file every
--- checkout shares by default, since nothing held its workers to what
--- its keys trust.
function shared_verdicts.chosen(environment?: {string:string}): boolean
  local value = shared_sqlite.setting(variable, environment)
  return value ~= "" and value ~= "0"
end

local schema <const> = cache_formats.verdicts

--- Hits as [`internal.build.test_hits`]'s `take` writes them -- a line per module, its path and the text its lines are
--- numbered in, a tab, then the lines it hit, ascending and comma-separated, a run of adjacent lines as its first, a
--- `+` and how many follow -- packed with each line or run's first as its distance from the last line before it, the
--- runs kept: what [`internal.build.test_hits`]'s `fold_row` reads where lines are distances. Most hits are runs of lines, so the
--- distances are small and few. What comes before the tab is carried as it is. Only a binary of this module's code
--- reads a row it packs: every verdict's key holds that code ([`internal.build.test_key`]'s `key_code`), so one that spelled
--- every line apart reaches none of these rows. This packs one line, a module's: the runner packs each as it spells
--- it ([`internal.build.test_hits`]'s `take`), once a run, so it is the core's ([`internal.cosmic.text`]'s `packed`): the
--- runner is serial, and a pattern rewrite of every row was 4.9 s of a full run's runner (0.7 s in C).
function shared_verdicts.packed_line(whole: string): string
  return packed_text(whole)
end

--- What to say of the statement that was to do `what` and failed for `why`: SQLite's extended code too, which tells
--- apart what the words of `disk I/O error` do not (a read, a write, a sync, a temporary file that could not be made).
local function unsettled(what: string, why: Failure): string
  local code = why.extended_code or why.code
  return what .. ": " .. tostring(why) .. (if code ~= nil then " (SQLite " .. tostring(code) .. ")" else "" end)
end

--- Whether `db`'s table of this format has its `parts` column, which a
--- file from a binary without it lacks.
local function has_parts(db: Sqlite.Handle): boolean?, string
  local rows, trouble = db:rows("SELECT 1 FROM pragma_table_info('" ..
      declared .. "') WHERE name = 'parts'")
  if rows == nil then return nil, unsettled("read the columns of " .. declared, trouble) end
  return #rows > 0, ""
end

--- Makes this format's tables when the file lacks one, or adds the
--- `parts` column to a table that lacks it, in one transaction. A file
--- that has them all is only read. A binary without the column may share the
--- file: its rows name no parts, until a run that names them stands on
--- one (`settle`). The tables observation-keyed runs shared
--- (`verdicts_v<n>`) are left as they are: a binary of that format
--- sharing the file still writes its own and ages its rows out, and none
--- of this one's reads them.
local function prepare(db: Sqlite.Handle): boolean, string
  local rows, trouble = db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN ('" .. declared ..
      "', '" .. stores .. "', '" .. observed .. "')")
  if rows == nil then return false, unsettled("list the tables", trouble) end
  if #rows > 2 then
    local named, named_trouble = has_parts(db)
    if named == nil then return false, named_trouble end
    if named then return true, "" end
  end
  local begun, begin_trouble = db:exec("BEGIN IMMEDIATE")
  if not begun then return false, unsettled("begin", begin_trouble) end
  local function steps(): boolean, string
    for _, statement in ipairs(schema) do
      local ok, statement_trouble = db:exec(statement)
      if not ok then return false, unsettled("make the tables", statement_trouble) end
    end
    -- Another run may have added it since the look above.
    local named, named_trouble = has_parts(db)
    if named == nil then return false, named_trouble end
    if named then return true, "" end
    local done, done_why = db:exec("ALTER TABLE " .. declared .. " ADD COLUMN parts TEXT NOT NULL DEFAULT ''")
    if not done then return false, unsettled("add the parts column", done_why) end
    return true, ""
  end
  local ok, step_trouble = steps()
  if not ok then
    local _, _ = db:exec("ROLLBACK")
    return false, step_trouble
  end
  local done, done_why = db:exec("COMMIT")
  if not done then return false, unsettled("commit", done_why) end
  return true, ""
end

--- Opens the cache at `path`, making it and its directory when missing,
--- in write-ahead mode ([`shared_sqlite.open`]).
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

--- The coverage and duration of the passing verdict under the declared
--- `key` ([`internal.build.declared_key`]), or nil: the key is the whole check.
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

--- What the test of `rest_key` read of the program's modules when it last passed, or nil.
function shared_verdicts.read_of(cache: shared_verdicts.Cache, rest_key: string): shared_verdicts.Read?, string
  local rows, trouble = cache.db:rows(
    "SELECT CAST(inflate(names) AS TEXT), digest, verdict FROM " .. observed .. " WHERE rest_key = ?1",
    { text(rest_key) })
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  return { rest_key = rest_key, names = row:text(1), digest = row:text(2), verdict = row:text(3) }, ""
end

--- Whether the cache holds what any test read of the program's modules ([`read_of`]); true where it cannot be told.
function shared_verdicts.holds_reads(cache: shared_verdicts.Cache): boolean
  local rows, _ = cache.db:rows("SELECT 1 FROM " .. observed .. " LIMIT 1")
  return rows == nil or #rows > 0
end

--- The digest of the bytes of the closure store at `address`, as a run
--- that had it kept it (`settle`), or nil.
function shared_verdicts.store_digest(cache: shared_verdicts.Cache,
                                      address: string): string?, string
  local rows, trouble = cache.db:rows(
    "SELECT digest FROM " .. stores .. " WHERE address = ?1", { text(address) })
  if rows == nil then return nil, tostring(trouble) end
  if rows[1] == nil then return nil, "" end
  return rows[1]:text(1), ""
end

--- How many rows the cache holds, and how many are of a test in
--- `tests` (each `"path name"`). For a run none of whose lookups found a
--- verdict, it tells whether the cache is empty or holds these very
--- tests under keys the run no longer reaches (a host, runtime or
--- harness that moved), which `unmatched` says.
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

--- `parts`, the digests a run's keys hold, as the run says them:
--- "name digest, name digest". Each is a name and a digest, in order.
--- Some, as the runtime's and the harness's, every key holds; others, as
--- the system's, the compiler's and the program's, only the keys of
--- modules given them.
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

--- The line a run asked for its key parts (`cosmic test --census`) says
--- where it says no `unmatched` line: `parts`, the digests the run's keys
--- hold, as `named` says them.
function shared_verdicts.key_parts(parts: {{string}}): string
  return "test: key parts: " .. shared_verdicts.named(parts)
end

--- How many rows the cache holds under each set of key parts its rows
--- name, the most first: what a run found in the cache before it
--- stood on or kept anything (`cosmic test --census`).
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

--- The identity ([`declared_key.host_split`]) and rest of the host a row
--- was reached on, as its `parts` name them ("host identity X, host
--- rest Y"); nil for either a row that names none, as one a run before
--- they were named kept.
function shared_verdicts.host_of(parts: string): shared_verdicts.NamedHost
  local identity, rest: string?, string? = nil, nil
  for item in (parts .. ", "):gmatch("(.-), ") do
    identity = identity or item:match("^host identity (%x+)$")
    rest = rest or item:match("^host rest (%x+)$")
  end
  return { identity = identity, rest = rest }
end

--- The identities of the hosts, other than `own`, whose rows the cache
--- holds and whose rest but for their kernel is `rest`: hosts that
--- differ from the one of identity `own` in its kernel's series and
--- Landlock ABI alone ([`declared_key.host_split`]), sorted. A gathering run looks a test up
--- under each one's key (internal/build/test_key.tl's `lookup`), in this order, and
--- the first row found settles it: a pass on any like host stands though
--- another like host failed the same key, since a failing run deletes its
--- row rather than leaving a mark (the failing share's own job fails CI).
function shared_verdicts.hosts_like(cache: shared_verdicts.Cache, rest: string,
                                    own: string): {string}?, string
  local rows, trouble = cache.db:rows("SELECT DISTINCT parts FROM " .. declared ..
      " WHERE parts LIKE '%host identity %'")
  if rows == nil then return nil, tostring(trouble) end
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    local named = shared_verdicts.host_of(row:text(1))
    local identity, there = named.identity, named.rest
    if identity ~= nil and there == rest and identity ~= own and seen[identity] ~= true then
      seen[identity] = true
      out[#out + 1] = identity
    end
  end
  table.sort(out)
  return out, ""
end

--- The line a run asked for its census (`cosmic test --census`) says of
--- what the cache held (`held`): each set of key parts and how many
--- rows it keys, "; " between them, or that it held none, so a report
--- says whether the run's own parts were among what it restored:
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

--- The line a run says where it looked `looked` tests up in the cache
--- at `path` and none stood though it holds rows (`census`), with
--- `parts`, the digests every key of the run holds (`named`), so two
--- runs' lines say which of them moved. Nil where the cache holds
--- nothing to stand on.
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

--- How hard a row's hits are deflated: the fastest level. The packed text is one small distance a line, mostly `1`,
--- which the default level (6) took about 1.5 ms a row to deflate, the most of a run's settle (about 6 s of a warm
--- `cosmic test --all build`, 3200 rows, and a serial 20 s of a whole run); level 1 takes a sixth of that and writes
--- about a fifth more bytes. Any level reads back through SQL's `inflate`.
local hits_level <const> = 1

--- `data` raw-deflated at [`hits_level`], through the core's codec: the harness reaches the host through raw bindings
--- (internal/build/harness_epoch.tl's `library`), and cosmic.compress would bring its stream library along. Nil and why where
--- the codec fails.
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

--- Writes what a run owes the cache, at `now_ns`, and drops what it no
--- longer keeps, in one transaction. `origin` names the checkout
--- writing each row, and `owed.parts` its key parts: a row stood on
--- that names none is stamped with them too, since its key, reached
--- again, holds the same.
function shared_verdicts.settle(cache: shared_verdicts.Cache, origin: string,
                                owed: shared_verdicts.Owed, now_ns: integer): boolean, string
  local db = cache.db
  local parts = owed.parts or ""
  local begun, begin_trouble = db:exec("BEGIN IMMEDIATE")
  if not begun then return false, unsettled("begin", begin_trouble) end
  local function steps(): boolean, string
    local tables: {string} = { declared }
    for _, key in ipairs(owed.failed) do
      for _, name in ipairs(tables) do
        local ok, trouble = db:run("DELETE FROM " .. name .. " WHERE key = ?1", { text(key) })
        if not ok then return false, unsettled("forget a failure", trouble) end
      end
    end
    for _, kept in ipairs(owed.kept) do
      local deflated, deflate_trouble = deflate(table.concat(kept.packed))
      if deflated == nil then return false, deflate_trouble end
      local ok, trouble = db:run(
        "INSERT OR REPLACE INTO " .. declared .. " (key, test, hits, elapsed_ns, used_ns, " ..
          "origin, parts) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        { text(kept.key), text(kept.test), { blob = deflated },
          { integer = kept.elapsed_ns }, { integer = now_ns }, text(origin), text(parts) })
      if not ok then return false, unsettled("keep a verdict", trouble) end
    end
    for _, key in ipairs(owed.used) do
      for _, name in ipairs(tables) do
        local ok, trouble = db:run("UPDATE " .. name .. " SET used_ns = ?1, " ..
            "parts = CASE WHEN parts = '' THEN ?3 ELSE parts END WHERE key = ?2",
          { { integer = now_ns }, text(key), text(parts) })
        if not ok then return false, unsettled("date a verdict", trouble) end
      end
      local ok, trouble = db:run("UPDATE " .. observed .. " SET used_ns = ?1 WHERE verdict = ?2",
        { { integer = now_ns }, text(key) })
      if not ok then return false, unsettled("date a verdict's reads", trouble) end
    end
    for _, rest_key in ipairs(owed.unread or {}) do
      local ok, trouble = db:run("DELETE FROM " .. observed .. " WHERE rest_key = ?1", { text(rest_key) })
      if not ok then return false, unsettled("forget reads", trouble) end
    end
    for _, read in ipairs(owed.reads or {}) do
      local names, deflate_trouble = deflate(read.names)
      if names == nil then return false, deflate_trouble end
      local ok, trouble = db:run("INSERT OR REPLACE INTO " .. observed ..
          " (rest_key, names, digest, verdict, used_ns) VALUES (?1, ?2, ?3, ?4, ?5)",
        { text(read.rest_key), { blob = names }, text(read.digest), text(read.verdict), { integer = now_ns } })
      if not ok then return false, unsettled("keep reads", trouble) end
    end
    local stored = owed.stores or {}
    local addresses: mut {string} = {}
    for address in pairs(stored) do
      addresses[#addresses + 1] = address
    end
    table.sort(addresses)
    -- A digest here that differs from the run's for the same address
    -- was reported by the run as an error ([`internal.build.test_key`]'s
    -- `mismatched`), which says the run's replaces it.
    for _, address in ipairs(addresses) do
      -- `addresses` holds the keys of `stored`, which nothing changes here.
      local digest = assert(stored[address], "an address listed from the keys of stored has a digest")
      local ok, trouble = db:run("INSERT OR REPLACE INTO " .. stores ..
          " (address, digest, used_ns) VALUES (?1, ?2, ?3)",
        { text(address), text(digest), { integer = now_ns } })
      if not ok then return false, unsettled("keep a store's digest", trouble) end
    end
    local bounds: {Bound} = { { name = declared, key = "key" }, { name = stores, key = "address" },
      { name = observed, key = "rest_key" } }
    for _, bound in ipairs(bounds) do
      local name, key = bound.name, bound.key
      local aged, age_trouble = db:run("DELETE FROM " .. name .. " WHERE used_ns < ?1",
        { { integer = now_ns - kept_ns } })
      if not aged then return false, unsettled("drop old rows of " .. name, age_trouble) end
      local bounded, bound_trouble = db:run("DELETE FROM " .. name ..
          " WHERE " .. key .. " IN (SELECT " .. key .. " FROM " .. name .. " " ..
          "ORDER BY used_ns DESC LIMIT -1 OFFSET " .. tostring(shared_verdicts.rows_kept(cache.path)) .. ")")
      if not bounded then return false, unsettled("bound " .. name, bound_trouble) end
    end
    return true, ""
  end
  local ok, trouble = steps()
  if not ok then
    local _, _ = db:exec("ROLLBACK")
    return false, trouble
  end
  local done, done_why = db:exec("COMMIT")
  if not done then return false, unsettled("commit", done_why) end
  return true, ""
end

return shared_verdicts
