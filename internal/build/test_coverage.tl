--- The `coverage` a run of `cosmic test` writes: each module's executable lines, whether the run hit them, and the
--- snapshot a run that hit the same lines leaves standing.

local type Coverage = require("cosmic.coverage")
local type Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local coverage_report = require("internal.build.coverage")
local type importer = require("internal.build.importer")

local type Module = importer.Module
local text = bind.text

local record TestCoverage
  --- What [`TestCoverage.write_module_coverage`] wrote: `lines` rows, one for each executable line, `hit` of them hit.
  record Written
    hit: integer
    lines: integer
  end
  --- A snapshot of `coverage`: the run that wrote it, and how many of its lines that run hit, of how many.
  record Snapshot
    ran_at_ns: integer
    hit: integer
    lines: integer
  end
end

local type Snapshot = TestCoverage.Snapshot

--- A map entry carried with its key, so a sorted walk of the keys needs no second lookup.
local record Keyed<T>
  key: string
  value: T
end

--- Orders [`Keyed`] entries by key; the keys of one map are distinct.
local function by_key<T>(a: Keyed<T>, b: Keyed<T>): boolean
  return a.key < b.key
end

--- The keys of `set`, ascending.
local function sorted_lines(set: {integer: any}): {integer}
  local out: mut {integer} = {}
  for line in pairs(set) do
    out[#out + 1] = line
  end
  table.sort(out)
  return out
end

--- Writes `coverage`'s rows of every module `each` visits (by path and source
--- hash) for `run_at_ns` with one statement, as [`coverage_report.lines_of`]
--- returns them one module at a time: each executable line, 1 where `hits` has
--- it and else 0. The lines are those the syntax tree gives of each source
--- ([`internal.build.coverage.syntax_lines`]), kept by its hash in the working database's
--- `executable`, which SQLite spreads into rows (`json_each`) rather than Lua
--- making and sorting a table for each of a thousand modules: some 0.45 s of
--- a run that ran one test. A module whose source the cache does not hold
--- yet is read first by `ensure`, which keeps it and returns why it could
--- not, or "". Returns the counts of what it wrote, or nil and why it wrote
--- none.
function TestCoverage.write_module_coverage(handle: Sqlite.Handle,
                                            each: function(function(string, string): boolean, string): boolean, string,
                                            ensure: function(string): string,
                                            hits: Coverage.Hits, run_at_ns: integer): TestCoverage.Written?, string
  local made, made_trouble = handle:exec(
    "CREATE TEMP TABLE IF NOT EXISTS run_modules (path TEXT PRIMARY KEY, source_hash TEXT NOT NULL) " ..
      "WITHOUT ROWID; CREATE TEMP TABLE IF NOT EXISTS run_hits (path TEXT NOT NULL, line INTEGER NOT NULL, " ..
      "PRIMARY KEY (path, line)) WITHOUT ROWID; DELETE FROM temp.run_modules; DELETE FROM temp.run_hits")
  if not made then return nil, tostring(made_trouble) end
  local prepared_modules, modules_trouble = handle:prepare(
    "INSERT INTO temp.run_modules (path, source_hash) VALUES (?1, ?2)")
  if prepared_modules == nil then return nil, tostring(modules_trouble) end
  local into_modules: Sqlite.Statement = prepared_modules
  local prepared_hits, hits_trouble = handle:prepare("INSERT OR IGNORE INTO temp.run_hits (path, line) VALUES (?1, ?2)")
  if prepared_hits == nil then
    into_modules:close()
    return nil, tostring(hits_trouble)
  end
  local into_hits: Sqlite.Statement = prepared_hits
  local filled, fill_trouble = each(function(path: string, hash: string): boolean, string
    local ok, trouble = into_modules:run({ path, hash })
    if not ok then return false, tostring(trouble) end
    for line, hit in pairs(hits[path] or {}) do
      if hit then
        ok, trouble = into_hits:run({ path, line })
        if not ok then return false, tostring(trouble) end
      end
    end
    return true, ""
  end)
  into_modules:close()
  into_hits:close()
  if not filled then return nil, fill_trouble end
  local missing, missing_trouble = handle:rows(
    "SELECT m.path FROM temp.run_modules m LEFT JOIN executable e ON e.source_hash = m.source_hash " ..
      "WHERE e.source_hash IS NULL ORDER BY m.path")
  if missing == nil then return nil, tostring(missing_trouble) end
  for _, row in ipairs(missing) do
    local trouble = ensure(row:text(1))
    if trouble ~= "" then return nil, trouble end
  end
  local written, write_trouble = handle:run(
    "INSERT INTO coverage (ran_at_ns, path, line, hit) " ..
      "SELECT ?1, m.path, j.value, EXISTS (SELECT 1 FROM temp.run_hits h WHERE h.path = m.path AND h.line = j.value) " ..
      "FROM temp.run_modules m JOIN executable e ON e.source_hash = m.source_hash, " ..
      "json_each('[' || replace(e.lines, ' ', ',') || ']') j ORDER BY m.path, j.value",
    { { integer = run_at_ns } })
  if not written then return nil, tostring(write_trouble) end
  -- How many rows that wrote, and how many of them are hit, counted from the rows themselves: asking `run_hits` which
  -- of its lines a module's executable lines hold spreads the module's lines again for each line hit.
  local totals, totals_trouble = handle:rows(
    "SELECT count(*), coalesce(sum(c.hit), 0) FROM coverage c JOIN temp.run_modules m ON m.path = c.path " ..
      "WHERE c.ran_at_ns = ?1", { { integer = run_at_ns } })
  local cleaned, clean_trouble = handle:exec("DELETE FROM temp.run_modules; DELETE FROM temp.run_hits")
  if totals == nil then return nil, tostring(totals_trouble) end
  if not cleaned then return nil, tostring(clean_trouble) end
  local counted = totals[1]
  if counted == nil then return nil, "the count of the rows written came back empty" end
  return { hit = counted:integer(2), lines = counted:integer(1) }, ""
end

--- Every line [`internal.build.coverage`] found for every non-vendor module
--- `modules` holds, added as a new snapshot for `run_at_ns`. Rows are
--- never replaced, only later pruned by `prune_history` of [`internal.build.test`], so a file's
--- coverage trend over the kept window of runs is a plain query away
--- rather than only the latest run's numbers.
---
--- Also writes, for every test that ran, which of the lines it hit into
--- `hits_by_test`, one row a test, tagged with the test's identity
--- ("path name", as `by_test` is keyed) and its hits as [`internal.build.test_hits`]'s `take`
--- wrote them when it finished, in parts to join. A test whose verdict stood is not in
--- `by_test`, since its row from the run that produced the verdict
--- still stands for it.
---
--- The lines each module has to hit are those of the text the checker read ([`coverage.lines_of`]).
---
--- `native_lines` are the core's own C lines ([`Coverage.native_lines`]),
--- or none when the tree is not the one that C belongs to. Returns the
--- snapshot, whose counts are over every module written for this run, for
--- the run's own summary, or nil and why; the caller then drops what was written.
function TestCoverage.write_coverage(handle: Sqlite.Handle, modules: {Module},
                                     native_lines: Coverage.Hits,
                                     hits: Coverage.Hits,
                                     by_test: {string: {string}},
                                     run_at_ns: integer): TestCoverage.Snapshot?, string
  local totals = { hit = 0, lines = 0 }
  local recorded, run_trouble = handle:run(
    "INSERT OR REPLACE INTO test_runs (ran_at_ns) VALUES (?1)",
    { { integer = run_at_ns } })
  if not recorded then
    return nil, tostring(run_trouble)
  end
  -- One statement a module: its lines as a JSON array, ascending, and
  -- whether each was hit as a string of 0s and 1s, which SQLite spreads into
  -- rows in a loop of its own (`json_each`) rather than Lua binding four
  -- values and stepping for each of some two hundred thousand.
  local coverage, prepare_trouble = handle:prepare(
    "INSERT INTO coverage (ran_at_ns, path, line, hit) " ..
      "SELECT ?1, ?2, j.value, CAST(substr(?4, j.key + 1, 1) AS INTEGER) FROM json_each(?3) j")
  if coverage == nil then
    return nil, tostring(prepare_trouble)
  end
  local per_test, test_trouble = handle:prepare(
    "INSERT INTO hits_by_test (ran_at_ns, test, hits) VALUES (?1, ?2, ?3)")
  if per_test == nil then
    coverage:close()
    return nil, tostring(test_trouble)
  end
  -- The core's own C sits among the modules by path: a core that
  -- observes it reports every line a block begins on, and a line is hit
  -- when some window's hits name it (see [`Coverage.native_lines`]).
  local by_source: mut {string: Module} = {}
  local sorted_native: mut {Keyed<{integer:boolean}>} = {}
  for _, m in ipairs(modules) do
    by_source[m.path] = m
  end
  for path, native in pairs(native_lines) do
    if by_source[path] == nil then
      sorted_native[#sorted_native + 1] = { key = path, value = native }
    end
  end
  -- `coverage` is WITHOUT ROWID, keyed (ran_at_ns, path, line):
  -- rows written in key order append at the right edge of the B-tree
  -- instead of splitting pages at random positions, which alone is
  -- most of the cost of writing them in hash order.
  table.sort(sorted_native, by_key)
  local test_rows: mut {Keyed<{string}>} = {}
  for test_name, test_hits in pairs(by_test) do
    test_rows[#test_rows + 1] = { key = test_name, value = test_hits }
  end
  table.sort(test_rows, by_key)
  local write_rows = function(): boolean, string
    -- The modules in one statement; the core's C one at a time below.
    local wrote, module_trouble = TestCoverage.write_module_coverage(handle,
      function(visit: function(string, string): boolean, string): boolean, string
        for _, m in ipairs(modules) do
          local visited, visit_trouble = visit(m.path, m.source_hash)
          if not visited then return false, visit_trouble end
        end
        return true, ""
      end,
      function(path: string): string
        local m = by_source[path]
        if m == nil then return path .. ": not a module of this run" end
        local found, trouble = coverage_report.lines_of(handle, m, hits)
        if found == nil then return m.file .. ": " .. trouble end
        return ""
      end,
      hits, run_at_ns)
    if wrote == nil then return false, module_trouble end
    totals.hit = totals.hit + wrote.hit
    totals.lines = totals.lines + wrote.lines
    for _, native in ipairs(sorted_native) do
      local path = native.key
      local hit_here = hits[path] or {}
      local per_line: coverage_report.LineHits = {}
      for line in pairs(native.value) do
        per_line[line] = hit_here[line] == true -- checked: view_written
      end
      local lines = sorted_lines(per_line) -- checked: any_use
      if #lines > 0 then
        local flags: mut {string} = {}
        for _, line in ipairs(lines) do
          if per_line[line] == true then
            flags[#flags + 1] = "1"
            totals.hit = totals.hit + 1
          else
            flags[#flags + 1] = "0"
          end
        end
        totals.lines = totals.lines + #lines
        local ok, write_trouble = coverage:run({ run_at_ns, path, "[" .. table.concat(lines, ",") .. "]",
          table.concat(flags) })
        if not ok then
          return false, tostring(write_trouble)
        end
      end
    end
    for _, test_row in ipairs(test_rows) do
      local test_name = test_row.key
      local ok, write_trouble = per_test:run({ run_at_ns, test_name, table.concat(test_row.value) })
      if not ok then
        return false, tostring(write_trouble)
      end
    end
    return true, ""
  end
  -- Keep the prepared statements from escaping when reporting a module's
  -- lines itself throws. Turn that exception into the same infrastructure
  -- error returned by an unsuccessful insert so the caller aborts the whole
  -- recording transaction.
  local made, trouble = false, ""
  local called, raised = pcall(function() made, trouble = write_rows() end)
  coverage:close()
  per_test:close()
  if not called then
    return nil, tostring(raised)
  end
  if not made then
    return nil, trouble
  end
  return { ran_at_ns = run_at_ns, hit = totals.hit, lines = totals.lines }, ""
end

--- The meta row that says what the newest snapshot holds: its [`TestCoverage.Snapshot`], then the key its rows follow
--- from.
local snapshot_memo <const> = "coverage_snapshot"

--- The newest snapshot of `coverage`, where it is the one [`TestCoverage.keep_snapshot`] recorded under `key`: what a
--- run of that key would write again, some two hundred thousand rows. Nil where it is another's, a run that recorded
--- none or an older tool's among them.
function TestCoverage.standing_snapshot(handle: Sqlite.Handle, key: string): Snapshot?
  local row, _ = handle:one("SELECT value, (SELECT max(ran_at_ns) FROM coverage) FROM meta WHERE key = ?1",
    { text(snapshot_memo) })
  if row == nil then return nil end
  local ran_at_ns, hit, lines, kept = row:text(1):match("^(%d+) (%d+) (%d+) (%x+)$")
  if ran_at_ns == nil or kept ~= key or row:as_text(2) ~= ran_at_ns then return nil end
  return { ran_at_ns = assert(math.tointeger(tonumber(ran_at_ns))), hit = assert(math.tointeger(tonumber(hit))),
    lines = assert(math.tointeger(tonumber(lines))) }
end

--- Records that `snapshot` follows from `key`, for [`TestCoverage.standing_snapshot`]. One that cannot be has the next
--- run write its rows again, and costs nothing else.
function TestCoverage.keep_snapshot(handle: Sqlite.Handle, snapshot: Snapshot, key: string)
  local _, _ = handle:run("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)", { text(snapshot_memo),
    text(string.format("%d %d %d %s", snapshot.ran_at_ns, snapshot.hit, snapshot.lines, key)) })
end

return TestCoverage
