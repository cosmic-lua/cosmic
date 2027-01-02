--- The `coverage` data that a `cosmic test` run writes: each module's executable lines, whether the run hit them, and
--- the snapshot left standing when a run hits the same lines.

local type Coverage = require("cosmic.coverage")
local type Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local coverage_report = require("internal.build.coverage")
local type importer = require("internal.build.importer")

local type Module = importer.Module
local text = bind.text

local record TestCoverage
  --- What [`TestCoverage.write_module_coverage`] wrote: `lines` rows, one for each executable line, `hit` of
  --- them hit.
  record Written
    hit: integer
    lines: integer
  end
  --- A snapshot of `coverage`: the run that wrote it, how many lines that run hit, and the total number of lines.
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

--- Returns the keys of `set` in ascending order.
local function sorted_lines<T>(set: {integer: T}): {integer}
  local out: mut {integer} = {}
  for line in pairs(set) do
    out[#out + 1] = line
  end
  table.sort(out)
  return out
end

--- Returns the hit-flag string for `lines` (line numbers joined by single spaces) as `row_statement` binds it, and
--- the number of lines hit. Each flag is "1" if `hit` contains the line and "0" otherwise.
local function flags_of(lines: string, count: integer, hit: {integer:boolean}?): string, integer
  if hit == nil or next(hit) == nil then return string.rep("0", count), 0 end
  local flags: mut {string} = {}
  local found = 0
  for line in lines:gmatch("%d+") do
    if hit[math.tointeger(tonumber(line)) or 0] == true then
      found = found + 1
      flags[#flags + 1] = "1"
    else
      flags[#flags + 1] = "0"
    end
  end
  return table.concat(flags), found
end

--- The statement that adds a module's row of `coverage_modules`: run, path, lines and their flags.
local row_statement <const> = "INSERT INTO coverage_modules (ran_at_ns, path, lines, hit) " ..
  "VALUES (?1, ?2, ?3, CAST(?4 AS BLOB))"

--- Writes a `coverage_modules` row for each module that `each` visits (by path and source hash) for `run_at_ns`. The
--- `coverage` view expands each row into one row per line, recording the module's executable lines (as returned by
--- [`coverage_report.lines_of`]) and which of them appear in `hits`. Those lines come from the syntax tree of each
--- source ([`internal.build.coverage.syntax_lines`]) and are cached by source hash in the working database's
--- `executable` table. If a module's source is not yet cached, `ensure` reads and caches it, returning an error
--- message on failure or "". A module with no executable lines gets no row. Returns the counts of written and hit
--- lines, or nil and an error message on failure.
function TestCoverage.write_module_coverage(handle: Sqlite.Handle,
                                            each: function(function(string, string): boolean, string): boolean, string,
                                            ensure: function(string): string,
                                            hits: Coverage.Hits, run_at_ns: integer): TestCoverage.Written?, string
  local read, read_trouble = handle:prepare("SELECT lines FROM executable WHERE source_hash = ?1")
  if read == nil then return nil, tostring(read_trouble) end
  local lines_row <close>: Sqlite.Statement = read
  local prepared, prepare_trouble = handle:prepare(row_statement)
  if prepared == nil then return nil, tostring(prepare_trouble) end
  local insert <close>: Sqlite.Statement = prepared
  local totals = { hit = 0, lines = 0 }
  local filled, fill_trouble = each(function(path: string, hash: string): boolean, string
    local row, trouble = lines_row:one({ hash })
    if row == nil then
      if trouble ~= nil then return false, tostring(trouble) end
      local why = ensure(path)
      if why ~= "" then return false, why end
      row, trouble = lines_row:one({ hash })
      if row == nil then
        if trouble ~= nil then return false, tostring(trouble) end
        return false, path .. ": no executable lines were kept"
      end
    end
    local lines = row:text(1)
    if lines == "" then return true, "" end
    local _, spaces = lines:gsub(" ", "")
    local count = spaces + 1
    local flags, found = flags_of(lines, count, hits[path])
    local ok, write_trouble = insert:run({ run_at_ns, path, lines, flags })
    if not ok then return false, tostring(write_trouble) end
    totals.hit = totals.hit + found
    totals.lines = totals.lines + count
    return true, ""
  end)
  if not filled then return nil, fill_trouble end
  return totals, ""
end

--- Writes a new coverage snapshot for `run_at_ns` covering every line [`internal.build.coverage`] found in each
--- non-vendor module in `modules`. Rows are never replaced and are only pruned later by `prune_history` in
--- [`internal.build.test_history`], so a file's coverage trend over the kept window of runs can be queried directly rather
--- than keeping only the latest run.
---
--- Also writes the lines hit by each test that ran into `hits_by_test`, one row per test. Each row is tagged with the
--- test's identity ("path name", as keyed in `by_test`) and the hit parts produced by `take` in
--- [`internal.build.test_hits`] to be joined. A test whose verdict stood is omitted from `by_test`, because its row
--- from the run that produced the verdict still stands.
---
--- The lines each module must hit are those from the text the checker read ([`coverage.lines_of`]).
---
--- `native_lines` holds the core's own C lines ([`Coverage.native_lines`]), or is empty when the tree is not the one
--- that C belongs to. Returns the snapshot with totals across every module written for this run, for the run's
--- summary. Returns nil and an error message on failure, and the caller then drops what was written.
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
  local coverage, prepare_trouble = handle:prepare(row_statement)
  if coverage == nil then
    return nil, tostring(prepare_trouble)
  end
  local per_test, test_trouble = handle:prepare(
    "INSERT INTO hits_by_test (ran_at_ns, test, hits) VALUES (?1, ?2, ?3)")
  if per_test == nil then
    coverage:close()
    return nil, tostring(test_trouble)
  end
  -- The core's own C sits among the modules by path. A core that observes it reports every line a block begins on,
  -- and a line is hit when some window's hits include it (see [`Coverage.native_lines`]).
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
  table.sort(sorted_native, by_key)
  local test_rows: mut {Keyed<{string}>} = {}
  for test_name, test_hits in pairs(by_test) do
    test_rows[#test_rows + 1] = { key = test_name, value = test_hits }
  end
  table.sort(test_rows, by_key)
  local write_rows = function(): boolean, string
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
      local per_line: mut {integer: boolean} = {}
      for line in pairs(native.value) do
        per_line[line] = hit_here[line] == true
      end
      local lines = sorted_lines(per_line)
      if #lines > 0 then
        local joined = table.concat(lines, " ")
        local flags, found = flags_of(joined, #lines, per_line)
        totals.hit = totals.hit + found
        totals.lines = totals.lines + #lines
        local ok, write_trouble = coverage:run({ run_at_ns, path, joined, flags })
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
  -- Keep the prepared statements from escaping if reporting a module's lines raises. Turn that error into the same
  -- infrastructure error returned by an unsuccessful insert so the caller aborts the whole recording transaction.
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

--- Returns the newest snapshot of `coverage` if [`TestCoverage.keep_snapshot`] recorded it under `key` (the snapshot
--- a run with that key would write again, one row per module). Returns nil if the newest snapshot belongs to a
--- different key, including a run that recorded no snapshot or one written by an older tool.
function TestCoverage.standing_snapshot(handle: Sqlite.Handle, key: string): Snapshot?
  local row, _ = handle:one("SELECT value, (SELECT max(ran_at_ns) FROM coverage_modules) FROM meta WHERE key = ?1",
    { text(snapshot_memo) })
  if row == nil then return nil end
  local ran_at_ns, hit, lines, kept = row:text(1):match("^(%d+) (%d+) (%d+) (%x+)$")
  if ran_at_ns == nil or kept ~= key or row:as_text(2) ~= ran_at_ns then return nil end
  return { ran_at_ns = assert(math.tointeger(tonumber(ran_at_ns))), hit = assert(math.tointeger(tonumber(hit))),
    lines = assert(math.tointeger(tonumber(lines))) }
end

--- Records that `snapshot` follows from `key`, for [`TestCoverage.standing_snapshot`]. If recording fails, the next
--- run writes its rows again at no other cost.
function TestCoverage.keep_snapshot(handle: Sqlite.Handle, snapshot: Snapshot, key: string)
  local _, _ = handle:run("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)", { text(snapshot_memo),
    text(string.format("%d %d %d %s", snapshot.ran_at_ns, snapshot.hit, snapshot.lines, key)) })
end

return TestCoverage
