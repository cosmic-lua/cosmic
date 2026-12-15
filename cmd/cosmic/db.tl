--- What the databases in the build directory hold, table by table: rows,
--- pages and bytes, from SQLite's own `dbstat` table, and how the
--- last few builds went. This is how growth gets named rather than
--- noticed, and how a change to what the build stores is judged by
--- what it costs.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local quoted = Sqlite.identifier
local clock = require("internal.build.clock")
local narrow = require("internal.build.narrow")
local plural = require("internal.build.plural")
local reboot = require("internal.build.reboot")
local work = require("internal.build.work")

local logger = require("internal.build.logger")
local log = logger.log
local verb_spec = require("cmd.cosmic.verb_spec")

local record databases
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
end

--- `value` right-aligned in `width` columns.
local function column(value: string, width: integer): string
  return string.rep(" ", width - #value) .. value
end

--- One database's tables and indexes, largest first, each with its
--- rows (for a table), its pages, the bytes those pages take, and the
--- bytes that are actually payload. Returns how many tables it saw.
local function describe(path: string): integer?, string
  local db, open_trouble = Sqlite.open(path)
  if db == nil then
    return nil, tostring(open_trouble)
  end
  local sizes, size_trouble = db:rows(
    "SELECT name, count(*), sum(pgsize), sum(payload) FROM dbstat " ..
      "GROUP BY name ORDER BY sum(pgsize) DESC, name")
  if sizes == nil then
    local _, _ = db:close()
    return nil, tostring(size_trouble)
  end
  local tables, table_trouble = db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table'")
  if tables == nil then
    local _, _ = db:close()
    return nil, tostring(table_trouble)
  end
  local is_table: mut {string:boolean} = {}
  for _, row in ipairs(tables) do
    is_table[row:text(1)] = true
  end
  local st, _ = Fs.stat(path)
  log:say(path .. "  " .. plural.count(if st ~= nil then st.size else 0 end, "byte"))
  log:say("  " .. column("rows", 8) .. column("pages", 8) ..
      column("bytes", 10) .. column("payload", 10) .. "  name")
  for _, row in ipairs(sizes) do
    local name, pages, bytes, payload = row:text(1), tostring(row:integer(2)), tostring(row:integer(3)),
      tostring(row:integer(4))
    local rows = ""
    if is_table[name] == true then
      local counted, count_trouble = db:rows(
        "SELECT count(*) FROM " .. quoted(name))
      if counted == nil then
        local _, _ = db:close()
        return nil, tostring(count_trouble)
      end
      local only = counted[1]
      if only == nil then
        local _, _ = db:close()
        return nil, "count(*) of " .. name .. " answered no row"
      end
      rows = tostring(only:integer(1))
    end
    log:say("  " .. column(rows, 8) .. column(pages, 8) .. column(bytes, 10) ..
        column(payload, 10) .. "  " .. name)
  end
  local _, _ = db:close()
  return #tables, ""
end

--- The last few rows of the working database's `builds`.
local function builds(path: string): boolean, string
  local db, open_trouble = Sqlite.open(path)
  if db == nil then
    return false, tostring(open_trouble)
  end
  local rows, trouble = db:rows(
    "SELECT run, ms, files, read, compiled, cached, verdict FROM builds " ..
      "ORDER BY run DESC LIMIT 5")
  local _, _ = db:close()
  if rows == nil then
    return false, tostring(trouble)
  end
  log:say("builds, latest first")
  for _, row in ipairs(rows) do
    log:say("  run " .. tostring(row:integer(1)) .. "  " .. tostring(row:integer(2)) .. " ms  " ..
        plural.count(row:integer(3), "file") .. " staged (" .. tostring(row:integer(4)) .. " read)  " ..
        tostring(row:integer(5)) .. " compiled, " .. tostring(row:integer(6)) .. " cached  " .. row:text(7))
  end
  return true, ""
end

--- How many of the slowest tests to name in the report.
local slowest_kept = 5

--- The slowest tests of the last-run `runs` rows, longest first, to
--- name which tests drag the suite out.
--- @param about whether a test module's rows are to be reported
local function slowest(path: string, about: function(string): boolean): boolean, string
  local db, open_trouble = Sqlite.open(path)
  if db == nil then
    return false, tostring(open_trouble)
  end
  local rows, trouble = db:rows(
    "SELECT path, test, elapsed_ns FROM runs ORDER BY elapsed_ns DESC")
  local _, _ = db:close()
  if rows == nil then
    return false, tostring(trouble)
  end
  local kept: mut {Sqlite.Row} = {}
  for _, row in ipairs(rows) do
    if #kept < slowest_kept and about(row:text(1)) then kept[#kept + 1] = row end
  end
  if #kept == 0 then
    return true, ""
  end
  log:say("slowest tests")
  for _, row in ipairs(kept) do
    local ns = row:integer(3)
    log:say("  " .. string.format("%.1f", ns / 1e9) .. "s  " .. row:text(1) ..
        " " .. row:text(2))
  end
  return true, ""
end

--- The columns that say which source a row is about, the first a table
--- has taken: a file's path, or a path that is a file's or a module's.
--- A table keyed only by a source's hash (`source_hash`, `sha256`) is
--- about the file with that hash.
local source_columns = { "file", "from_file", "path", "source_hash", "sha256" }

--- A database to read a file mapping from: its `path` and the `sql` that
--- selects a key and the file it stands for.
local record Source
  path: string
  sql: string
end

--- The source file each module name and each source hash stands for,
--- from whichever of the two databases hold one: `cosmic.db`'s modules
--- and `build.db`'s derived rows and staged files, unless `working`
--- is false.
local function module_files(root: string, working: boolean): {string:string}?, string
  local files: mut {string:string} = {}
  local layout = build_paths.resolve(root)
  local sources: mut {Source} = { { path = layout.projection, sql = "SELECT path, file FROM modules" } }
  if working then
    table.insert(sources, { path = layout.working, sql = "SELECT path, file FROM derived" })
    table.insert(sources, { path = layout.working, sql = "SELECT source_hash, file FROM derived" })
    table.insert(sources, { path = layout.working, sql = "SELECT sha256, path FROM files" })
  end
  for _, source in ipairs(sources) do
    local path = source.path
    local present_status, present_trouble = Fs.status(path)
    if present_status == nil then
      return nil, tostring(present_trouble)
    end
    local present = present_status.exists
    if present then
      local db, open_trouble = Sqlite.open(path)
      if db == nil then
        return nil, tostring(open_trouble)
      end
      local rows, trouble = db:rows(source.sql)
      local _, _ = db:close()
      if rows == nil then
        return nil, path .. ": " .. tostring(trouble)
      end
      for _, row in ipairs(rows) do
        files[row:text(1)] = row:text(2)
      end
    end
  end
  return files, ""
end

--- One database's tables that say which source each row is about, each
--- with how many of its rows `about` keeps, for the tables that keep
--- any. Returns how many rows it kept.
local function describe_under(path: string, about: function(string): boolean): integer?, string
  local db, open_trouble = Sqlite.open(path)
  if db == nil then
    return nil, tostring(open_trouble)
  end
  local tables, table_trouble = db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")
  if tables == nil then
    local _, _ = db:close()
    return nil, tostring(table_trouble)
  end
  log:say(path)
  log:say("  " .. column("rows", 8) .. "  name")
  local kept = 0
  for _, row in ipairs(tables) do
    local name = row:text(1)
    local columns, column_trouble = db:rows(
      "SELECT name FROM pragma_table_info(?1)", { { text = name } })
    if columns == nil then
      local _, _ = db:close()
      return nil, tostring(column_trouble)
    end
    local has: mut {string:boolean} = {}
    for _, c in ipairs(columns) do
      has[c:text(1)] = true
    end
    local chosen: string? = nil
    for _, candidate in ipairs(source_columns) do
      if chosen == nil and has[candidate] == true then chosen = candidate end
    end
    if chosen ~= nil then
      local values, value_trouble = db:rows(
        "SELECT " .. quoted(chosen) .. " FROM " .. quoted(name))
      if values == nil then
        local _, _ = db:close()
        return nil, tostring(value_trouble)
      end
      local count = 0
      for _, value in ipairs(values) do
        if about(value:as_text(1) or "") then count = count + 1 end
      end
      if count > 0 then
        log:say("  " .. column(tostring(count), 8) .. "  " .. name)
        kept = kept + count
      end
    end
  end
  local _, _ = db:close()
  return kept, ""
end

--- Whether the working database at `path` is there and of this tool's
--- schema, so that it is read. One of another schema is another tool's,
--- whose rows this tool's code may misread: it is said once on stderr
--- ([`work.tell_other_schema`]) and none of it beyond its schema is read.
--- Nil and why where that cannot be told.
local function readable(path: string): boolean?, string
  local present_status, present_trouble = Fs.status(path)
  if present_status == nil then return nil, tostring(present_trouble) end
  local present = present_status.exists
  if not present then return false, "" end
  local db, open_trouble = Sqlite.open(path)
  if db == nil then return nil, tostring(open_trouble) end
  local other, other_trouble = work.other_schema(db)
  local _, _ = db:close()
  if other == nil then
    if other_trouble ~= "" then return nil, other_trouble end
    return true, ""
  end
  work.tell_other_schema("db", path, other)
  return false, ""
end

--- `cosmic db [path...]`: describes `cosmic.db`, `carried.db` (what
--- the tool built from cosmic's own tree carries) and `build.db` under
--- the working directory, each one there is but a `build.db` of another
--- schema ([`readable`]), and how many closure stores
--- the build directory's `stores` holds and their bytes. It ends in its
--- summary on stderr and returns the exit code. Paths narrow it to the rows about the sources
--- under them: each table's count of those rows, and the slowest of
--- those tests. The coverage rows counted are every kept run's, not only
--- the latest.
--- @param argv the command line, re-entered if this binary embeds a
---   stale copy of [`cmd.cosmic.db`] itself -- see [`internal.build.reboot.stale_exit`]
local function run(argv: {string}): integer
  local started = Clock.monotonic_ns()
  local parsed, parse_trouble = Flags.parse(argv, 2, {})
  if parsed == nil then
    log:complain("db: " .. parse_trouble)
    return 2
  end
  local absolute, root_trouble = Fs.absolute(".")
  if absolute == nil then
    log:complain("db: " .. tostring(root_trouble))
    return 1
  end
  local root: string = absolute
  local code = reboot.stale_exit(argv, true)
  if code ~= nil then
    return code
  end
  local layout = build_paths.resolve(root)
  local working, working_trouble = readable(layout.working)
  if working == nil then
    log:complain("db: " .. layout.working .. ": " .. working_trouble)
    return 1
  end
  local paths = narrow.paths(root, parsed.words)
  local files: {string:string} = {}
  if #paths > 0 then
    local found, files_trouble = module_files(root, working)
    if found == nil then
      log:complain("db: " .. files_trouble)
      return 1
    end
    files = found
  end
  -- A row is about a source under the paths when its value is that
  -- source's path, the name of a module compiled from it, or its hash.
  local function about(value: string): boolean
    if narrow.holds(paths, value) then
      return true
    end
    local file = files[value]
    return file ~= nil and narrow.holds(paths, file)
  end
  local seen = 0
  local tables = 0
  local rows = 0
  local described = { layout.projection, layout.carried }
  if working then table.insert(described, layout.working) end
  for _, path in ipairs(described) do
    local present, present_trouble = Fs.status(path)
    if present == nil then
      log:complain("db: " .. tostring(present_trouble))
      return 1
    end
    if present.exists then
      local counted, trouble: integer?, string
      if #paths > 0 then
        counted, trouble = describe_under(path, about)
      else
        counted, trouble = describe(path)
      end
      if counted == nil then
        log:complain("db: " .. path .. ": " .. trouble)
        return 1
      end
      seen = seen + 1
      if #paths > 0 then
        rows = rows + counted
      else
        tables = tables + counted
      end
      if path == layout.working then
        if #paths == 0 then
          local ok, build_trouble = builds(path)
          if not ok then
            log:complain("db: " .. path .. ": " .. build_trouble)
            return 1
          end
        end
        local ok, slow_trouble = slowest(path, about)
        if not ok then
          log:complain("db: " .. path .. ": " .. slow_trouble)
          return 1
        end
      end
    end
  end
  -- The stores of test modules' closures a sandboxed `cosmic test`
  -- gives its workers ([`internal.build.closure_store`]'s `write`), as a whole:
  -- not the store of no module beside them (`base-<address>.db`,
  -- internal.build.test_key's `base_name`), which the census digests and no worker
  -- is given.
  if #paths == 0 then
    local stores = layout.stores
    local listed, _ = Fs.list(stores)
    local count, bytes = 0, 0
    for _, entry in ipairs(listed or {}) do
      if entry:sub(1, 5) ~= "base-" then
        local st, _ = Fs.stat(stores .. "/" .. entry)
        count, bytes = count + 1, bytes + (if st ~= nil then st.size else 0 end)
      end
    end
    if count > 0 then
      log:say(stores .. "  " .. plural.count(count, "closure store") .. ", " .. plural.count(bytes, "byte"))
    end
  end
  if seen == 0 then
    local _, _ = logger.summary("db", "no database under " .. layout.directory .. "; build first, " ..
        clock.took(started))
    return 1
  end
  if #paths > 0 then
    local under = table.concat(paths, ", ")
    if rows == 0 then
      local _, _ = logger.summary("db", "no row is about " .. under .. ", " ..
          clock.took(started))
      return 1
    end
    local _, _ = logger.summary("db", plural.count(rows, "row") .. " about " .. under .. " in " ..
        plural.count(seen, "database") .. ", " .. clock.took(started))
    return 0
  end
  local _, _ = logger.summary("db", plural.count(tables, "table") .. " in " .. plural.count(seen, "database") .. ", " ..
      clock.took(started))
  return 0
end

--- The `db` verb as [`cmd/cosmic/verb_list.tl`] lists it.
databases.spec = {
  name = "db",
  summarizes_failure = true,
  guide = "none: reports on the tree's databases for its maintainers, described by `cosmic help db`",
  tests = { "cmd.cosmic.verbs_store_test" },
  run = run,
  bare = false,
  reads = true,
  takes = "the sources whose rows to count",
}

return databases
