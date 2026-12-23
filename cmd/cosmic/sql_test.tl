local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Sqlite = require("cosmic.sqlite")
local sql = require("cmd.cosmic.sql")
local bare = require("internal.build.bare")
local support = require("internal.build.test_support_fixture")

local function argv_of(words: {string}): {string}
  local argv: mut {string} = { "sql" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  return argv
end

--- What one run wrote, stream by stream.
local record Written
  out: mut {string}
  err: mut {string}
  --- The summary, as stderr would end in it; "" when the run gave none.
  mut summary: string
end

local function run(root: string, words: {string}, input?: string): integer, Written
  local written: Written = { out = {}, err = {}, summary = "" }
  local code = sql.run(argv_of(words), root, {
    out = function(line: string): boolean, string
      written.out[#written.out + 1] = line
      return true, ""
    end,
    err = function(line: string) written.err[#written.err + 1] = line end,
    summary = function(detail: string)
      assert(written.summary == "", "a second summary: " .. written.summary)
      written.summary = "sql: " .. detail
    end,
  }, bare.stdin_of(input))
  return code, written
end

local function query(path: string, statement: string): {string}?, string
  local opened = assert(sql.open({ name = path, path = path }))
  local lines, trouble = sql.query(opened, statement)
  assert(opened:close())
  return lines, trouble
end

local function test_rows_come_back_one_line_each_with_cells_escaped()
  local root = support.sql_project()
  local path = support.build_dir(root) .. "/cosmic.db"
  local lines = assert(query(path, "SELECT a, b FROM t ORDER BY rowid"))
  assert(#lines == 6, #lines)
  assert(lines[1] == "a\tb", lines[1])
  assert(lines[2] == "1\tone", lines[2])
  assert(lines[3] == "\\N\tX'00FF'", lines[3])
  assert(lines[4] == "1.5\ttab\\tand\\\\", lines[4])
  assert(lines[5] == "2.0\t", lines[5])
  -- No stored control byte reaches the terminal, and the text "\N" is
  -- told apart from NULL.
  assert(lines[6] == "3\t\\x1B[31m\\x7F\\\\N", lines[6])
  -- A statement with no rows still names its columns.
  local none = assert(query(path, "SELECT a, b AS \"tab\tbed\" FROM t WHERE 0"))
  assert(#none == 1 and none[1] == "a\ttab\\tbed", none[1])
  -- Rows go to stdout; complaints and the summary go to stderr.
  local code, written = run(root, { "SELECT a FROM t WHERE a > 1 AND a < 3 ORDER BY a" })
  assert(code == 0)
  assert(#written.out == 3 and written.out[1] == "a" and written.out[2] == "1.5" and
      written.out[3] == "2.0", table.concat(written.out, "|"))
  assert(#written.err == 0, table.concat(written.err, "|"))
  assert(String.starts_with(written.summary, "sql: 2 rows from " .. support.build_dir(root) .. "/cosmic.db, "),
    written.summary)
  code, written = run(root, { "SELECT a FROM t WHERE 0" })
  assert(code == 0 and #written.out == 1 and written.out[1] == "a")
  assert(written.summary:find("^sql: 0 rows") ~= nil, written.summary)
  -- A parameter is refused rather than read as NULL.
  local unbound, unbound_trouble = query(path, "SELECT a FROM t WHERE a = ?")
  assert(unbound == nil and unbound_trouble ==
      "the statement takes 1 parameter; cosmic sql binds none", unbound_trouble)
  code, written = run(root, { "SELECT ?1, ?2" })
  assert(code == 5 and #written.out == 0)
  assert(support.nth(written.err, 1):find("takes 2 parameters", 1, true) ~= nil, written.err[1])
  -- A statement with no columns prints no header, and counts no row.
  code, written = run(root, { "PRAGMA query_only = 1" })
  assert(code == 0 and #written.out == 0, table.concat(written.out, "|"))
  assert(written.summary:find("^sql: 0 rows") ~= nil, written.summary)
  assert(Fs.remove_tree(root))
end

local function test_sqlite_refuses_every_write()
  local root = support.sql_project()
  local path = support.build_dir(root) .. "/cosmic.db"
  local before = assert(Fs.read(path))
  for _, statement in ipairs({
      "INSERT INTO t VALUES (3, 'three')",
      "UPDATE t SET a = 0",
      "DELETE FROM t",
      "DROP TABLE t",
      "CREATE TABLE u (a)",
      "CREATE TEMP TABLE u (a)",
      "PRAGMA user_version = 7",
      "VACUUM;",
      "VACUUM INTO '" .. root .. "/copy.db'",
      "ATTACH '" .. root .. "/new.db' AS n",
      "ATTACH ':memory:' AS m",
      "ANALYZE;",
      "SELECT 1; DELETE FROM t",
  }) do
    local lines, trouble = query(path, statement)
    assert(lines == nil, statement .. " ran")
    assert(trouble ~= "", statement)
    assert(run(root, { statement }) == 5, statement)
  end
  -- A PRAGMA that sets is refused too, but setting query_only again.
  for _, statement in ipairs({
      "PRAGMA query_only = 0",
      "PRAGMA writable_schema = 1",
  }) do
    assert(run(root, { statement }) == 5, statement)
  end
  assert(assert(Fs.read(path)) == before, "the database changed")
  -- The attached-database limit stops both before SQLite makes a file.
  assert(not assert(Fs.status(root .. "/copy.db")).exists, "VACUUM INTO made a file")
  assert(not assert(Fs.status(root .. "/new.db")).exists, "ATTACH made a file")
  assert(Fs.remove_tree(root))
end

--- An ATTACH is refused with the reason and the way across files, not SQLite's bare limit.
local function test_an_attach_says_why_and_what_to_do()
  local root = support.sql_project()
  local path = support.build_dir(root) .. "/cosmic.db"
  local lines, trouble = query(path, "ATTACH ':memory:' AS old")
  assert(lines == nil)
  assert(trouble:find("one read-only statement on one database", 1, true), trouble)
  assert(trouble:find("Sqlite.open(path, { writable = true })", 1, true), trouble)
  assert(trouble:find("ATTACH", 1, true), trouble)
  assert(Fs.remove_tree(root))
end

--- A read-only open must not make <db>-wal and <db>-shm beside a WAL-mode
--- database whose -wal is gone, nor leave them there.
local function test_a_query_leaves_no_wal_or_shm_beside_the_database()
  local root = assert(Fs.mkdtemp("cosmic-sql-wal-test-"))
  local path = root .. "/wal.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("PRAGMA journal_mode = WAL; CREATE TABLE t (a); INSERT INTO t VALUES (1)"))
  assert(db:close())
  assert(not assert(Fs.status(path .. "-wal")).exists and not assert(Fs.status(path .. "-shm")).exists,
    "the last connection's close left them")
  local opened = assert(sql.open({ name = path, path = path }))
  local lines = assert(sql.query(opened, "SELECT a FROM t"))
  assert(#lines == 2 and lines[2] == "1", table.concat(lines, "|"))
  assert(opened:close())
  assert(not assert(Fs.status(path .. "-wal")).exists, "a query made a -wal")
  assert(not assert(Fs.status(path .. "-shm")).exists, "a query made a -shm")
  assert(Fs.remove_tree(root))
end

--- An immutable open never reads a -wal, so `open` gives it only a
--- database with no frames outside the file: a build's database, mid-run,
--- holds commits only in its -wal, and a query must see them.
local function test_a_query_sees_commits_that_live_only_in_the_wal()
  local root = assert(Fs.mkdtemp("cosmic-sql-wal-frames-test-"))
  local path = root .. "/wal.db"
  local writer = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0; " ..
      "CREATE TABLE t (a); INSERT INTO t VALUES (1)"))
  assert(writer:exec("PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO t VALUES (2)"))
  local wal = assert(Fs.stat(path .. "-wal"))
  assert(wal.size > 0, "the commit is not in the -wal")
  local opened = assert(sql.open({ name = path, path = path }))
  local lines = assert(sql.query(opened, "SELECT count(*) FROM t"))
  assert(lines[2] == "2", "a query missed a commit that lives in the -wal: " .. support.nth(lines, 2))
  assert(opened:close())
  assert(writer:close())
  assert(Fs.remove_tree(root))
end

--- The -wal gains frames after `open` has looked and before its immutable
--- open is made (`between` stands for that gap): the second look sends it
--- the ordinary way, so the query still sees the commit.
local function test_a_commit_that_reaches_the_wal_during_the_open_is_seen()
  local root = assert(Fs.mkdtemp("cosmic-sql-wal-race-test-"))
  local path = root .. "/wal.db"
  local writer = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0; " ..
      "CREATE TABLE t (a); INSERT INTO t VALUES (1)"))
  assert(writer:exec("PRAGMA wal_checkpoint(TRUNCATE)"))
  assert(assert(Fs.stat(path .. "-wal")).size == 0)
  local opened = assert(sql.open({ name = path, path = path }, function()
    assert(writer:exec("INSERT INTO t VALUES (2)"))
  end))
  local lines = assert(sql.query(opened, "SELECT count(*) FROM t"))
  assert(lines[2] == "2", "a commit that reached the -wal during the open was missed: " .. support.nth(lines, 2))
  assert(opened:close())
  assert(writer:close())
  assert(Fs.remove_tree(root))
end

--- A row that cannot be written stops the statement there.
local function test_a_failed_write_stops_the_statement()
  local root = support.sql_project()
  local endless = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c"
  local lines: mut {string} = {}
  local complaints: mut {string} = {}
  local summarized = { value = "" }
  local code = sql.run(argv_of({ endless }), root, {
    out = function(line: string): boolean, string
      lines[#lines + 1] = line
      if #lines == 3 then
        return false, "Broken pipe"
      end
      return true, ""
    end,
    err = function(line: string) complaints[#complaints + 1] = line end,
    summary = function(detail: string) summarized.value = detail end,
  })
  assert(code == 5, code)
  assert(#lines == 3, #lines)
  assert(#complaints == 1 and complaints[1]:find("Broken pipe", 1, true) ~= nil,
    table.concat(complaints, "|"))
  assert(summarized.value == "", "a failure was summarized: " .. summarized.value)
  assert(Fs.remove_tree(root))
end

--- Rows are written as they are stepped: one that fails on its third row
--- has written the first two.
local function test_rows_are_written_before_the_statement_finishes()
  local root = support.sql_project()
  local failing = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) " ..
    "SELECT x, CASE WHEN x = 3 THEN abs(-9223372036854775807 - 1) ELSE 0 END AS y FROM c"
  local code, written = run(root, { failing })
  assert(code == 5)
  assert(#written.out == 3 and written.out[1] == "x\ty" and written.out[2] == "1\t0" and
      written.out[3] == "2\t0", table.concat(written.out, "|"))
  assert(#written.err == 1 and written.summary == "")
  assert(Fs.remove_tree(root))
end

local function test_a_missing_database_and_bad_sql_fail()
  local root = support.sql_project()
  local missing = support.build_dir(root) .. "/nothing.db"
  local opened, trouble = sql.open({ name = missing, path = missing })
  assert(opened == nil and trouble == "no such database: " .. missing, trouble)
  assert(run(root, { "SELECT 1", missing }) == 5)
  -- A missing build.db is named in full, with whose build directory was
  -- looked in.
  local working = support.build_dir(root) .. "/build.db"
  local code, written = run(root, { "--build", "SELECT 1" })
  assert(code == 5 and #written.out == 0)
  assert(written.err[1] == "cosmic: sql: " .. working .. ": no such database: " .. working ..
      "; the build directory is the working directory's, never a project's above it",
    written.err[1])
  assert(written.summary == "", written.summary)
  assert(not assert(Fs.status(missing)).exists, "opening made the file")
  local lines, why = query(support.build_dir(root) .. "/cosmic.db", "SELEC 1")
  assert(lines == nil and why:find("syntax error", 1, true) ~= nil, why)
  assert(run(root, { "SELECT nope FROM t" }) == 5)
  -- A table that is not there is answered with the line that lists those that are.
  local db = support.build_dir(root) .. "/cosmic.db"
  code, written = run(root, { "SELECT * FROM nope", db })
  assert(code == 5 and support.nth(written.err, 1):find("no such table: nope; `cosmic sql " .. db .. "` lists the tables", 1, true) ~= nil,
    written.err[1])
  code, written = run(root, { "SELECT * FROM nope", "-" }, assert(Fs.read(db)))
  assert(code == 5 and support.nth(written.err, 1):find("`cosmic sql -` lists the tables", 1, true) ~= nil, written.err[1])
  -- Anything but a regular file is refused before SQLite opens it: a
  -- FIFO would block the open forever. A link to a database is followed.
  local dir, why_dir = sql.open({ name = "o", path = support.build_dir(root) })
  assert(dir == nil and why_dir == "not a regular file (its kind is dir), so not a database", why_dir)
  assert(run(root, { "SELECT 1", support.build_dir(root) }) == 5)
  assert(Fs.symlink(support.build_dir(root) .. "/cosmic.db", root .. "/link.db"))
  assert(run(root, { "SELECT count(*) FROM t", root .. "/link.db" }) == 0)
  assert(Fs.remove_tree(root))
end

--- A statement opening with `.` is the sqlite3 shell's command, which SQLite refuses as a syntax error: the refusal names
--- the query that lists the tables, and, for the build directory's databases, `cosmic cache`.
local function test_a_shell_dot_command_is_answered_with_the_query_that_lists_the_tables()
  local root = support.sql_project()
  local code, written = run(root, { " .tables" })
  assert(code == 5 and #written.out == 0, table.concat(written.out, "|"))
  local said = support.nth(written.err, 1)
  assert(said:find("syntax error", 1, true) ~= nil, said)
  assert(said:find("`SELECT name FROM sqlite_schema WHERE type='table'` names the tables, and `cosmic cache` lists the databases",
    1, true) ~= nil, said)
  local listed, listed_written = run(root, { "SELECT name FROM sqlite_schema WHERE type='table' AND name = 't'" })
  assert(listed == 0 and table.concat(listed_written.out, "|") == "name|t", table.concat(listed_written.out, "|"))
  -- an SQL comment before it is skipped; `cosmic cache` is named for a database of the build directory however it is named,
  -- and for no other
  code, written = run(root, { "/* first */ -- then\n.schema" })
  said = support.nth(written.err, 1)
  assert(code == 5 and said:find("names the tables, and `cosmic cache`", 1, true) ~= nil, said)
  code, written = run(root, { ".tables", support.build_dir(root) .. "/cosmic.db" })
  said = support.nth(written.err, 1)
  assert(code == 5 and said:find("names the tables, and `cosmic cache`", 1, true) ~= nil, said)
  assert(Fs.write(root .. "/other.db", (assert(Fs.read(support.build_dir(root) .. "/cosmic.db")))))
  code, written = run(root, { ".tables", root .. "/other.db" })
  said = support.nth(written.err, 1)
  assert(code == 5 and said:find("names the tables", 1, true) ~= nil and said:find("cosmic cache", 1, true) == nil, said)
  -- a file has no `cosmic cache`; a syntax error of any other statement gets no hint
  code, written = run(root, { ".schema", "-", "--as", "csv" }, "a\n1\n")
  said = support.nth(written.err, 1)
  assert(code == 5 and said:find("names the tables", 1, true) ~= nil and said:find("cosmic cache", 1, true) == nil, said)
  code, written = run(root, { "SELEC 1" })
  said = support.nth(written.err, 1)
  assert(code == 5 and said:find("sqlite3 shell", 1, true) == nil, said)
  assert(Fs.remove_tree(root))
end

--- `--build` reads a working database of another schema, another
--- tool's, as it is, and says once that it does: every other verb reads
--- none of one ([`internal.build.work.tell_other_schema`]).
local function test_build_says_it_reads_a_database_of_another_schema()
  local root = support.sql_project()
  local working = support.build_dir(root) .. "/build.db"
  local db = assert(Sqlite.open(working, { writable = true }))
  assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID; " ..
      "INSERT INTO meta VALUES ('schema', 'another')"))
  assert(db:close())
  local code, written = run(root, { "--build", "SELECT value FROM meta" })
  assert(code == 0, table.concat(written.err, "\n"))
  assert(written.out[2] == "another", table.concat(written.out, "|"))
  assert(#written.err == 1 and written.err[1] == "cosmic: sql: " .. working ..
      " is of schema another, not this tool's; reading it as it is, as another tool wrote it",
    table.concat(written.err, "\n"))
  assert(Fs.remove_tree(root))
end

local function test_a_command_line_it_cannot_read_is_a_usage_error()
  local root = support.sql_project()
  assert(run(root, {}) == 2)
  assert(run(root, { "SELECT", "1" }) == 2)
  assert(run(root, { "--nope", "SELECT 1" }) == 2)
  assert(run(root, { "SELECT 1", "" }) == 2)
  local code, written = run(root, { "--build", "SELECT 1", "a.csv" })
  assert(code == 2 and #written.out == 0)
  assert(support.nth(written.err, 1):find("--build asks the build's own database, so takes no file", 1, true) ~= nil,
    written.err[1])
  -- A refused command line gets its complaint and no summary.
  assert(written.summary == "", written.summary)
  -- After "--" a word is the statement, even one that looks like an option.
  assert(run(root, { "--", "--build" }) == 5)
  assert(Fs.remove_tree(root))
end

--- A temporary directory holding the data files of the tests of files.
local function data(): string
  local dir = assert(Fs.mkdtemp("cosmic-sql-from-test-"))
  assert(Fs.write(dir .. "/accounts.json",
    '[{"id": 1, "type": "checking", "balance": 100.5, "tags": ["a", "b"], "active": true},' ..
      ' {"id": 2, "type": "savings", "balance": 50, "active": false},' ..
      ' {"id": 3, "type": "checking", "balance": 20, "note": null}]'))
  assert(Fs.write(dir .. "/owners.jsonl", '{"id": 1, "who": "ann"}\n\n{"id": 2, "who": "bob"}\n'))
  assert(Fs.write(dir .. "/nested.json", '{"a": {"rows": [{"n": 1}, {"n": 2}, {"n": 4}]}}'))
  assert(Fs.write(dir .. "/notes.txt", "hello"))
  assert(Fs.write(dir .. "/bad.json", "{"))
  return dir
end

local function test_a_file_answers_a_statement_in_the_rows_format()
  local dir = data()
  local code, written = run(dir, { "SELECT type, sum(balance) AS total, count(*) FROM accounts GROUP BY type ORDER BY type", dir .. "/accounts.json" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == "type\ttotal\tcount(*)\nchecking\t120.5\t2\nsavings\t50\t1",
    table.concat(written.out, "|"))
  assert(written.summary:find("^sql: 2 rows from " .. dir:gsub("%p", "%%%0") ..
      "/accounts.json, %d+ ms$") ~= nil, written.summary)
  -- json_extract reaches a nested value; a boolean is 0 or 1.
  code, written = run(dir, { "SELECT json_extract(tags, '$[1]'), active FROM accounts WHERE id = 1", dir .. "/accounts.json" })
  assert(code == 0 and written.out[2] == "b\t1", table.concat(written.out, "|"))
  assert(Fs.remove_tree(dir))
end

local function test_several_files_join_and_a_name_can_be_given()
  local dir = data()
  local code, written = run(dir, { "SELECT who, balance FROM accounts a JOIN owners o ON o.id = a.id ORDER BY who", dir .. "/accounts.json", dir .. "/owners.jsonl" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "|") == "who\tbalance|ann\t100.5|bob\t50", table.concat(written.out, "|"))
  -- A name before the file's own, and a name for a file whose stem is not one.
  code, written = run(dir, { "SELECT count(*) FROM acct JOIN p USING (id)", "acct=" .. dir .. "/accounts.json", "p=" .. dir .. "/owners.jsonl" })
  assert(code == 0 and written.out[2] == "2", table.concat(written.err, "|"))
  -- Two files with one stem are refused, naming the fix.
  code, written = run(dir, { "SELECT 1", dir .. "/accounts.json", "accounts=" .. dir .. "/owners.jsonl" })
  assert(code == 2 and support.nth(written.err, 1):find("two tables are named accounts", 1, true) ~= nil, written.err[1])
  assert(support.nth(written.err, 1):find("name one: <name>=<file>", 1, true))
  assert(written.summary == "", written.summary)
  -- A stem that is no identifier is made one.
  assert(Fs.write(dir .. "/my-data 2024.json", '[{"x": 1}]'))
  code, written = run(dir, { "SELECT x FROM my_data_2024", dir .. "/my-data 2024.json" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(Fs.write(dir .. "/2024.json", '[{"x": 1}]'))
  code, written = run(dir, { "SELECT x FROM _2024", dir .. "/2024.json" })
  assert(code == 0, table.concat(written.err, "|"))
  code, written = run(dir, { "SELECT 1", "1x=" .. dir .. "/2024.json" })
  assert(code == 2 and support.nth(written.err, 1):find("begins with a letter", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_as_and_at_belong_to_the_file_before_them()
  local dir = data()
  local code, written = run(dir, { "SELECT (SELECT sum(n) FROM nested), (SELECT count(*) FROM accounts)", dir .. "/nested.json", "--at", "$.a.rows", dir .. "/accounts.json" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(written.out[2] == "7\t3", table.concat(written.out, "|"))
  -- --as reads a file by another name than its extension's.
  assert(Fs.write(dir .. "/lines.dat", '{"a": 1}\n{"a": 2}\n'))
  code, written = run(dir, { "SELECT sum(a) FROM lines", dir .. "/lines.dat", "--as", "ndjson" })
  assert(code == 0 and written.out[2] == "3", table.concat(written.err, "|"))
  -- One given before the first of several files belongs to none; a line's
  -- only file takes it from anywhere.
  code, written = run(dir, { "SELECT 1", "--at", "$.a", dir .. "/nested.json", dir .. "/accounts.json" })
  assert(code == 2 and support.nth(written.err, 1):find("--at follows the file it is for", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "--at", "$.a.rows", "SELECT sum(n) FROM nested", dir .. "/nested.json" })
  assert(code == 0 and written.out[2] == "7", table.concat(written.err, "|"))
  code, written = run(dir, { "--as", "json", "SELECT 1" })
  assert(code == 2 and support.nth(written.err, 1):find("--as is for a file: name one after the statement", 1, true) ~= nil, written.err[1])
  -- A path that does not read, a path that is not there, a format that is not one.
  code, written = run(dir, { "SELECT 1", dir .. "/nested.json", "--at", "$.a[" })
  assert(code == 2 and support.nth(written.err, 1):find("--at $.a[:", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/nested.json", "--at", "$.zz" })
  assert(code == 5 and support.nth(written.err, 1):find('no value at pointer "/zz"', 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/nested.json", "--as", "xml" })
  assert(code == 2 and support.nth(written.err, 1):find("dataset: no format xml (known: csv, json, ndjson, tsv)", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/lines.dat", "--as", "ndjson", "--at", "$.a" })
  assert(code == 5 and support.nth(written.err, 1):find("takes no path", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- `--at` is a singular JSONPath query, as `cosmic json` reads one:
--- `$` first, indices from 0 or from the end, and nothing that can
--- match many values.
local function test_at_is_a_singular_jsonpath_query()
  local dir = data()
  local nested = dir .. "/nested.json"
  local code, written = run(dir, { "SELECT n FROM nested", nested, "--at", "$.a.rows[0]" })
  assert(code == 0 and written.out[2] == "1", table.concat(written.out, "|") .. table.concat(written.err, "|"))
  code, written = run(dir, { "SELECT n FROM nested", nested, "--at", "$['a']['rows'][-1]" })
  assert(code == 0 and written.out[2] == "4", table.concat(written.out, "|") .. table.concat(written.err, "|"))
  for _, case in ipairs({
      { "a.rows", "a query starts with `$`" },
      { "$.a.rows[?@.n]", "filters (`?`) are not in the subset cosmic reads" },
      { "$.a.rows[*]", "--at names one value, and `*` and `..` can match many" },
  }) do
    code, written = run(dir, { "SELECT 1", nested, "--at", support.nth(case, 1) })
    assert(code == 2 and support.nth(written.err, 1):find("--at " .. support.nth(case, 1) .. ": ", 1, true) ~= nil and
        support.nth(written.err, 1):find(support.nth(case, 2), 1, true) ~= nil and not support.nth(written.err, 1):find("json: ", 1, true), written.err[1])
  end
  assert(Fs.remove_tree(dir))
end

local function test_standard_input_needs_as()
  local dir = data()
  local code, written = run(dir, { "SELECT sum(a) FROM stdin", "-", "--as", "ndjson" }, '{"a": 1}\n{"a": 5}\n')
  assert(code == 0, table.concat(written.err, "|"))
  assert(written.out[2] == "6" and written.summary:find("rows? from standard input") ~= nil, written.summary)
  code, written = run(dir, { "SELECT sum(a) FROM t", "t=-", "--as", "json" }, '[{"a": 2}]')
  assert(code == 0 and written.out[2] == "2", table.concat(written.err, "|"))
  code, written = run(dir, { "SELECT 1", "-" }, "[]")
  assert(code == 2 and support.nth(written.err, 1):find("standard input has no extension", 1, true) ~= nil, written.err[1])
  assert(support.nth(written.err, 1):find("--as", 1, true))
  code, written = run(dir, { "SELECT 1", "-", "--as", "json" })
  assert(code == 5 and support.nth(written.err, 1):find("standard input: none in this test", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- `-` reads a database from standard input, kept in a file while the statement runs, since SQLite
--- opens a database by its path; other bytes are data, which `--as` names the format of.
local function test_dash_reads_a_database_from_standard_input()
  local root = assert(Fs.mkdtemp("cosmic-sql-stdin-test-"))
  local path = root .. "/s.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (n INTEGER); INSERT INTO t VALUES (3), (4)"))
  assert(db:close())
  local bytes = assert(Fs.read(path))
  local code, written = run(root, { "SELECT sum(n) AS s FROM t", "-" }, bytes)
  assert(code == 0 and written.out[2] == "7", table.concat(written.err, "|"))
  code, written = run(root, { "-" }, bytes)
  assert(code == 0 and table.concat(written.out, "\n"):find("t", 1, true) ~= nil, table.concat(written.err, "|"))
  code, written = run(root, { "SELECT 1", "-" }, "a,b\n1,2\n")
  assert(code == 2 and support.nth(written.err, 1):find("give --as", 1, true) ~= nil, table.concat(written.err, "|"))
  code, written = run(root, { "SELECT 1", "-" })
  assert(code == 5 and support.nth(written.err, 1):find("standard input: none in this test", 1, true) ~= nil,
    table.concat(written.err, "|"))
  assert(Fs.remove_tree(root))
end

local function test_no_statement_prints_the_schema()
  local dir = data()
  local code, written = run(dir, { dir .. "/accounts.json" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == table.concat({
    "accounts: 3 rows",
    "  active   integer|null",
    "  balance  integer|real",
    "  id       integer",
    "  note     null",
    "  tags     null|text",
    "  type     text",
    "  _json    text",
    '  sample: {"active":true,"balance":100.5,"id":1,"tags":["a","b"],"type":"checking"}',
  }, "\n"), table.concat(written.out, "\n"))
  assert(written.summary:find("^sql: 1 table from ") ~= nil, written.summary)
  code, written = run(dir, { dir .. "/accounts.json", dir .. "/owners.jsonl" })
  assert(code == 0 and written.summary:find("^sql: 2 tables from ") ~= nil, written.summary)
  local text = table.concat(written.out, "\n")
  assert(text:find("\nowners: 2 rows\n  id     integer\n  who    text\n  _json  text\n  sample: ", 1, true), text)
  assert(Fs.remove_tree(dir))
end

local function test_a_missing_name_is_answered_with_the_names_there_are()
  local dir = data()
  local code, written = run(dir, { "SELECT balanse FROM accounts", dir .. "/accounts.json" })
  assert(code == 5 and #written.out == 0)
  assert(written.err[1] == "cosmic: sql: " .. dir .. "/accounts.json: no such column: balanse; " ..
      "columns: active, balance, id, note, tags, type, _json", written.err[1])
  assert(written.summary == "", written.summary)
  code, written = run(dir, { "SELECT * FROM account", dir .. "/accounts.json" })
  assert(code == 5 and support.nth(written.err, 1):find("no such table: account; tables: accounts$") ~= nil, written.err[1])
  code, written = run(dir, { "SELECT nope FROM accounts, owners", dir .. "/accounts.json", dir .. "/owners.jsonl" })
  assert(code == 5 and support.nth(written.err, 1):find("no such column: nope; columns: accounts: active, " ..
      "balance, id, note, tags, type, _json; owners: id, who, _json$") ~= nil, written.err[1])
  -- Another failure gets no hint.
  code, written = run(dir, { "SELECT FROM", dir .. "/accounts.json" })
  assert(code == 5 and not support.nth(written.err, 1):find("columns:", 1, true), written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_a_file_refuses_every_write_and_leaves_the_file_alone()
  local dir = data()
  local before = assert(Fs.read(dir .. "/accounts.json"))
  for _, statement in ipairs({
      "INSERT INTO accounts (id) VALUES (9)",
      "UPDATE accounts SET balance = 0",
      "DELETE FROM accounts",
      "DROP TABLE accounts",
      "CREATE TABLE u (a)",
      "CREATE TEMP TABLE u (a)",
      "CREATE VIEW v AS SELECT 1",
      "VACUUM INTO '" .. dir .. "/copy.db'",
      "SELECT 1; DELETE FROM accounts",
  }) do
    local code, written = run(dir, { statement, dir .. "/accounts.json" })
    assert(code == 5, statement .. " ran")
    assert(#written.out == 0 and written.summary == "", statement)
  end
  assert(assert(Fs.read(dir .. "/accounts.json")) == before)
  assert(not assert(Fs.status(dir .. "/copy.db")).exists, "VACUUM INTO made a file")
  local code, written = run(dir, { "ATTACH '" .. dir .. "/new.db' AS n", dir .. "/accounts.json" })
  assert(code == 5 and #written.out == 0)
  assert(not assert(Fs.status(dir .. "/new.db")).exists, "ATTACH made a file")
  code = run(dir, { "ATTACH ':memory:' AS m", dir .. "/accounts.json" })
  assert(code == 5, "ATTACH ':memory:' ran")
  assert(Fs.remove_tree(dir))
end

local function test_a_file_refuses_an_unknown_extension_invalid_json_and_a_missing_file()
  local dir = data()
  local code, written = run(dir, { "SELECT 1", dir .. "/notes.txt" })
  assert(code == 2 and support.nth(written.err, 1):find("unknown extension .txt (known: .csv, .json, .jsonl, .ndjson, .tab, .tsv)", 1, true) ~= nil,
    written.err[1])
  assert(support.nth(written.err, 1):find("give --as", 1, true))
  code, written = run(dir, { "SELECT 1", dir .. "/notes.txt", "--as", "json" })
  assert(code == 5 and support.nth(written.err, 1):find("notes.txt: json: invalid JSON", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/bad.json" })
  assert(code == 5 and support.nth(written.err, 1):find("bad.json: json: invalid JSON at line 1", 1, true) ~= nil, written.err[1])
  assert(#written.out == 0 and written.summary == "", written.summary)
  code, written = run(dir, { "SELECT 1", dir .. "/none.json" })
  assert(code == 5 and support.nth(written.err, 1):find("none.json", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- The words are one statement, then files; or files alone, the first of
--- them there. What reads as neither is refused with what to give.
local function test_the_words_are_a_statement_then_files()
  local dir = data()
  for _, case in ipairs({
      { words = { "nosuch.csv" }, why = "no such file: nosuch.csv; a statement is quoted as one argument" },
      { words = { "select", "1" }, why = "no such file: select; a statement is quoted as one argument" },
      { words = { "", dir .. "/accounts.json" }, why = "a file's name is empty" },
      { words = { "no such.csv" }, why = "no such file: no such.csv" },
      { words = { "--at", "$", "SELECT 1" }, why = "--at is for a file: name one after the statement" },
      { words = { "--raw", "SELECT 1" }, why = "--raw is for a file: name one after the statement" },
      { words = { dir .. "/accounts.json", "SELECT 1" }, why = "give one statement, quoted as one argument, before its files" },
      { words = { "SELECT 1" }, why = "name a file to ask, `cosmic sql '<statement>' <file>`" },
      { words = { "--db", "x.db", "SELECT 1" }, why = "no such option: --db; name the file after the statement" },
      { words = { "--from", "x.csv", "SELECT 1" }, why = "no such option: --from; name the file after the statement" },
      { words = { "--store", "SELECT 1" }, why = "no such option: --store; `cosmic docs` and `cosmic uses` read" },
  }) do
    local refused, said = run(dir, case.words)
    assert(refused == 2 and support.nth(said.err, 1):find(case.why, 1, true) ~= nil, said.err[1])
  end
  -- After the statement a word is a file, so one that is not there fails as a file.
  for _, name in ipairs({ "no such.csv", "q=no such.csv", ".hid" }) do
    local missed, said = run(dir, { "SELECT 1", name })
    assert(missed == 5 and support.nth(said.err, 1):find("No such file", 1, true) ~= nil, said.err[1])
  end
  -- A file that is there is a file, whatever its name.
  assert(Fs.write(dir .. "/a (1).csv", "n\n5\n"))
  local named, described = run(dir, { dir .. "/a (1).csv" })
  assert(named == 0 and described.out[1] == "a_1_: 1 row", table.concat(described.err, "|"))
  local code: integer
  local written: Written
  code, written = run(dir, { "SELECT 1", "SELECT 2", dir .. "/accounts.json" })
  assert(code == 2 and support.nth(written.err, 1):find("one statement", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", "" })
  assert(code == 2 and support.nth(written.err, 1):find("a file's name is empty", 1, true) ~= nil, written.err[1])
  -- With neither a statement nor a file there is nothing to do.
  code, written = run(dir, {})
  assert(code == 2, table.concat(written.err, "|"))
  assert(Fs.remove_tree(dir))
end

local function test_a_line_refuses_a_second_standard_input_and_a_repeated_as_or_at()
  local dir = data()
  local code, written = run(dir, { "SELECT 1", "x=-", "--as", "ndjson", "y=-", "--as", "ndjson" }, '{"a": 1}\n')
  assert(code == 2 and support.nth(written.err, 1):find("standard input can be read once", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/lines.dat", "--as", "json", "--as", "ndjson" })
  assert(code == 2 and support.nth(written.err, 1):find("--as is given twice for", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/nested.json", "--at", "$.a", "--at", "$.a.rows" })
  assert(code == 2 and support.nth(written.err, 1):find("--at is given twice for", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_a_column_with_no_types_and_a_control_byte_in_a_name()
  local dir = data()
  assert(Fs.write(dir .. "/empty.json", "[]"))
  local code, written = run(dir, { dir .. "/empty.json" })
  assert(code == 0 and written.out[2] == "  _json  -", table.concat(written.out, "|"))
  assert(Fs.write(dir .. "/ctl.json", '[{"a\\u001bb": 1}]'))
  code, written = run(dir, { "SELECT nope FROM ctl", dir .. "/ctl.json" })
  assert(code == 5 and support.nth(written.err, 1):find("columns: a\\x1Bb, _json", 1, true) ~= nil, written.err[1])
  assert(not support.nth(written.err, 1):find("\27", 1, true))
  assert(Fs.remove_tree(dir))
end

local function test_a_missing_file_names_its_path_once_and_usage_shows_as_and_at()
  local dir = data()
  local code, written = run(dir, { "SELECT 1", dir .. "/none.json" })
  local _, count = support.nth(written.err, 1):gsub("none.json", "")
  assert(code == 5 and count == 1, written.err[1])
  code, written = run(dir, {})
  assert(code == 2 and support.nth(written.err, 1):find("; usage: cosmic sql ['<statement>'] [--build | [<name>=]<file|->", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- A directory holding a CSV, a TSV and a JSON file to join.
local function delimited(): string
  local dir = data()
  assert(Fs.write(dir .. "/people.csv",
    '\xEF\xBB\xBFid,name,zip,score\r\n1,"Ann, Jr.",02134,9.5\r\n2,"Bob ""B""",,7\r\n3,Cy,10001,\r\n'))
  assert(Fs.write(dir .. "/scores.tsv", "id\tpoints\n1\t10\n2\t20\n"))
  return dir
end

local function test_a_csv_joins_a_json_file()
  local dir = delimited()
  local code, written = run(dir, { "SELECT name, balance FROM people JOIN accounts USING (id) ORDER BY id", dir .. "/people.csv", dir .. "/accounts.json" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "|") == "name\tbalance|Ann, Jr.\t100.5|Bob \"B\"\t50|Cy\t20", table.concat(written.out, "|"))
  code, written = run(dir, { "SELECT sum(score + points), count(zip) FROM people JOIN scores USING (id)", dir .. "/people.csv", dir .. "/scores.tsv" })
  assert(code == 0 and written.out[2] == "46.5\t1", table.concat(written.out, "|") .. table.concat(written.err))
  assert(Fs.remove_tree(dir))
end

local function test_raw_belongs_to_the_file_before_it_and_keeps_text()
  local dir = delimited()
  local code, written = run(dir, { "SELECT typeof(p.score), p.zip = '', typeof(s.points) FROM people p JOIN scores s ON p.id = CAST(s.id AS text) WHERE p.id = '2'", dir .. "/people.csv", "--raw", dir .. "/scores.tsv" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(written.out[2] == "text\t1\tinteger", table.concat(written.out, "|"))
  code, written = run(dir, { "SELECT 1", "--raw", dir .. "/people.csv", dir .. "/scores.tsv" })
  assert(code == 2 and support.nth(written.err, 1):find("--raw follows the file it is for", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/people.csv", "--raw", "--raw" })
  assert(code == 2 and support.nth(written.err, 1):find("--raw is given twice", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/accounts.json", "--raw" })
  assert(code == 5 and support.nth(written.err, 1):find("no raw cells", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_no_statement_prints_the_schema_of_a_csv()
  local dir = delimited()
  local code, written = run(dir, { dir .. "/people.csv" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == table.concat({
    "people: 3 rows",
    "  id     integer",
    "  name   text",
    "  zip    integer|null|text",
    "  score  integer|null|real",
    '  sample: {"id":1,"name":"Ann, Jr.","zip":"02134","score":9.5}',
  }, "\n"), table.concat(written.out, "\n"))
  assert(Fs.remove_tree(dir))
end

local function test_standard_input_reads_csv_with_as()
  local dir = delimited()
  local code, written = run(dir, { "SELECT sum(n), count(*) FROM stdin", "-", "--as", "csv" },
    "n,label\n1,a\n2,b\n")
  assert(code == 0 and written.out[2] == "3\t2", table.concat(written.err, "|"))
  code, written = run(dir, { "SELECT b FROM stdin", "-", "--as", "tsv" }, "a\tb\n1\tx\n")
  assert(code == 0 and written.out[2] == "x", table.concat(written.err, "|"))
  code, written = run(dir, { "SELECT 1", "-" }, "a\n1\n")
  assert(code == 2 and support.nth(written.err, 1):find("csv, json, ndjson, tsv", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_csv_faults_name_the_file_and_the_place_and_at_is_refused()
  local dir = delimited()
  assert(Fs.write(dir .. "/ragged.csv", "a,b\n1,2\n3\n"))
  assert(Fs.write(dir .. "/open.csv", 'a,b\n1,"2\n'))
  local code, written = run(dir, { "SELECT 1", dir .. "/ragged.csv" })
  assert(code == 5 and support.nth(written.err, 1):find("ragged.csv: csv: the record has 1 field, the header 2 at line 3, column 1", 1, true) ~= nil,
    written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/open.csv" })
  assert(code == 5 and support.nth(written.err, 1):find("unclosed quote opened at line 2, column 3", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/people.csv", "--at", "$.a" })
  assert(code == 5 and support.nth(written.err, 1):find("the csv format takes no path", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/scores.tsv", "--at", "$.a" })
  assert(code == 5 and support.nth(written.err, 1):find("the tsv format takes no path", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

local function test_a_csv_keeps_its_header_order_and_a_one_column_blank_line()
  local dir = data()
  assert(Fs.write(dir .. "/wide.csv", "z,a,m\n1,2,3\n"))
  local code, written = run(dir, { "SELECT * FROM wide", dir .. "/wide.csv" })
  assert(code == 0 and written.out[1] == "z\ta\tm", table.concat(written.err, "|") .. support.nth(written.out, 1))
  code, written = run(dir, { dir .. "/wide.csv" })
  assert(written.out[2] == "  z  integer" and written.out[3] == "  a  integer", table.concat(written.out, "|"))
  assert(Fs.write(dir .. "/one.csv", "a\n1\n\n3\n\n"))
  code, written = run(dir, { "SELECT count(*), count(a) FROM one", dir .. "/one.csv" })
  assert(code == 0 and written.out[2] == "3\t2", table.concat(written.err, "|") .. table.concat(written.out, "|"))
  assert(Fs.remove_tree(dir))
end

--- `--to csv` writes RFC 4180 alone to stdout, a header first, NULL an
--- empty field and '' a quoted empty one, and its summary on stderr.
local function test_to_csv_writes_data_alone_and_its_summary_on_stderr()
  local dir = delimited()
  local code, written = run(dir, { "--to", "csv", "SELECT name, n, NULL AS z, '' AS e, 2.5 AS r FROM stdin WHERE n > 10", "-", "--as", "csv" },
    'id,name,n\n1,a,5\n2,"b, ""c""",20\n3,,30\n')
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == 'name,n,z,e,r\n"b, ""c""",20,,"",2.5\n,30,,"",2.5',
    table.concat(written.out, "\n"))
  assert(written.summary:find("^sql: 2 rows from standard input") ~= nil,
    written.summary)
end

--- A CSV or TSV written back out gains no column: its table holds its
--- own columns alone, one named `_json` among them, where JSON's rows end
--- in a `_json` of their own.
local function test_a_csv_round_trip_adds_no_column()
  local dir = delimited()
  local text = 'id,note,_json\n1,"a, b",x\n2,,{}\n'
  local code, written = run(dir, { "--to", "csv", "SELECT * FROM p", "p=-", "--as", "csv" }, text)
  assert(code == 0 and table.concat(written.out, "\n") .. "\n" == text, table.concat(written.out, "\n"))
  code, written = run(dir, { "SELECT * FROM scores", dir .. "/scores.tsv" })
  assert(code == 0 and table.concat(written.out, "|") == "id\tpoints|1\t10|2\t20", table.concat(written.out, "|"))
  code, written = run(dir, { "--to", "ndjson", "SELECT * FROM stdin", "-", "--as", "csv" },
    '_json\nx\n"{""b"":1}"\n')
  assert(code == 0 and table.concat(written.out, "|") == '{"_json":"x"}|{"_json":"{\\"b\\":1}"}',
    table.concat(written.out, "|") .. table.concat(written.err, "|"))
  code, written = run(dir, { "-", "--as", "csv" }, "_json\nx\n")
  assert(code == 0 and written.out[3] == '  sample: {"_json":"x"}', table.concat(written.out, "|"))
  code, written = run(dir, { "SELECT _json FROM stdin", "-", "--as", "csv" }, "a\n1\n")
  assert(code == 5 and support.nth(written.err, 1):find("no such column: _json; columns: a$") ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- An empty column name is a field like any other: `""` in the header, so
--- the header is no blank line and a reader keeps the column.
local function test_to_csv_writes_an_empty_column_name_quoted()
  local dir = delimited()
  local code, written = run(dir, { "--to", "csv", "SELECT 1 AS \"\", 2 AS b", dir .. "/people.csv" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == '"",b\n1,2', table.concat(written.out, "\n"))
  assert(Fs.remove_tree(dir))
end

--- A field that begins with a byte order mark is quoted, so a reader that
--- drops a BOM at the start of its text keeps it: a column name's, which
--- is the header's first field, reads back as written.
local function test_to_csv_quotes_a_field_that_begins_with_a_byte_order_mark()
  local dir = delimited()
  local bom = "\xEF\xBB\xBF"
  local code, written = run(dir, { "--to", "csv", "SELECT 1 AS \"" .. bom .. "id\", '" .. bom .. "x' AS v, 'a" .. bom .. "' AS w",
    dir .. "/people.csv" })
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") == '"' .. bom .. 'id",v,w\n1,"' .. bom .. 'x",a' .. bom,
    table.concat(written.out, "\n"))
  code, written = run(dir, { "--to", "csv", "SELECT \"" .. bom .. "id\", v FROM stdin", "-", "--as", "csv" },
    '"' .. bom .. 'id",v\n1,"' .. bom .. 'x"\n')
  assert(code == 0 and table.concat(written.out, "\n") == '"' .. bom .. 'id",v\n1,"' .. bom .. 'x"',
    table.concat(written.err, "|") .. table.concat(written.out, "\n"))
  assert(Fs.remove_tree(dir))
end

--- `--to ndjson` writes an object per row, its members the columns in
--- order and named apart, and a result of `_json` alone as its text.
local function test_to_ndjson_writes_a_row_an_object_in_column_order()
  local dir = delimited()
  local input = '{"a":1,"b":"x\\"q"}\n{"a":3,"b":"y","c":{"d":[1,2]}}\n'
  local code, written = run(dir, { "--to", "ndjson", "SELECT b, a, a * 1.5 AS f, a, NULL AS z FROM stdin ORDER BY a", "-", "--as", "ndjson" }, input)
  assert(code == 0, table.concat(written.err, "|"))
  assert(table.concat(written.out, "\n") ==
      '{"b":"x\\"q","a":1,"f":1.5,"a_2":1,"z":null}\n{"b":"y","a":3,"f":4.5,"a_2":3,"z":null}',
    table.concat(written.out, "\n"))
  code, written = run(dir, { "--to", "ndjson", "SELECT _json FROM stdin WHERE a > 1", "-", "--as", "ndjson" }, input)
  assert(code == 0 and table.concat(written.out, "\n") == '{"a":3,"b":"y","c":{"d":[1,2]}}',
    table.concat(written.out, "\n"))
  assert(written.summary:find("^sql: ") ~= nil, written.summary)
end

--- What `--to` cannot write fails the statement, naming the row, and
--- gets no summary; a format it does not know, or no statement, is a
--- usage error; and `--to` is no database of its own.
local function test_to_refuses_what_it_cannot_write()
  local dir = delimited()
  for _, case in ipairs({
      { "SELECT x'00ff' AS b", "row 1: column 1 is a blob" },
      { "SELECT CAST(x'ff' AS TEXT) AS t", "row 1: column 1: json: cannot encode a string that is not UTF-8" },
      { "SELECT 1 AS \"\xff\"", "row 1: column 1's name is not UTF-8" },
      { "SELECT 'not json' AS _json", "row 1: _json is not a JSON object's text on one line" },
      { "SELECT 5 AS _json", "row 1: _json is not a JSON object's text on one line" },
      { "SELECT '{\"a\":' || char(10) || '1}' AS _json", "row 1: _json is not a JSON object's text on one line" },
  }) do
    local code, written = run(dir, { "--to", "ndjson", support.nth(case, 1), "-", "--as", "csv" }, "a\n1\n")
    assert(code == 5 and support.nth(written.err, 1):find(support.nth(case, 2), 1, true) ~= nil, tostring(written.err[1]))
    assert(written.summary == "", written.summary)
  end
  local code, written = run(dir, { "--to", "xml", "SELECT 1", "-", "--as", "csv" }, "a\n1\n")
  assert(code == 2 and support.nth(written.err, 1):find("--to takes csv or ndjson, not xml; usage: ", 1, true) ~= nil,
    written.err[1])
  code, written = run(dir, { "--to", "csv", "-", "--as", "csv" }, "a\n1\n")
  assert(code == 2 and support.nth(written.err, 1):find("--to writes a statement's rows", 1, true) ~= nil, written.err[1])
  local root = support.sql_project()
  code, written = run(root, { "--to", "csv", "SELECT 1 AS one", support.build_dir(root) .. "/cosmic.db" })
  assert(code == 0 and table.concat(written.out, "\n") == "one\n1", table.concat(written.err, "|"))
end

--- JSON keys tell case apart, so only a name repeated exactly is renamed.
local function test_to_ndjson_renames_only_an_exact_repeat()
  local dir = delimited()
  local code, written = run(dir, { "--to", "ndjson", "SELECT a, a AS A, a, a AS a_2 FROM stdin", "-", "--as", "csv" }, "a\n1\n")
  assert(code == 0 and written.out[1] == '{"a":1,"A":1,"a_2":1,"a_2_2":1}', tostring(written.out[1]))
end

--- A file that opens with SQLite's header is read as a database, whatever
--- its name. With no statement its tables are listed, as a data file's are.
local function test_a_file_reads_a_sqlite_database_as_itself()
  local dir = data()
  local path = dir .. "/sessions.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE sessions (id INTEGER PRIMARY KEY, name TEXT, n); " ..
      "INSERT INTO sessions (name, n) VALUES ('a', 1), ('b', 2); CREATE VIEW names AS SELECT name FROM sessions"))
  assert(db:close())
  local code, written = run(dir, { "SELECT name FROM sessions ORDER BY id", path })
  assert(code == 0 and table.concat(written.out, "|") == "name|a|b", table.concat(written.err, "|"))
  assert(String.starts_with(written.summary, "sql: 2 rows from " .. path .. ", "), written.summary)
  local described = "names: 2 rows|  name  TEXT|sessions: 2 rows|  id    INTEGER|  name  TEXT|  n     -"
  code, written = run(dir, { path })
  assert(code == 0 and table.concat(written.out, "|") == described, table.concat(written.out, "|"))
  assert(String.starts_with(written.summary, "sql: 1 table and 1 view from " .. path .. ", "), written.summary)
  -- One that cannot be read says why, and the rest still list.
  local broken = dir .. "/broken.db"
  local writer = assert(Sqlite.open(broken, { writable = true }))
  assert(writer:exec("CREATE TABLE a (x); CREATE TABLE gone (y); CREATE VIEW b AS SELECT y FROM gone; DROP TABLE gone"))
  assert(writer:close())
  code, written = run(dir, { broken })
  assert(code == 0 and written.out[1] == "a: 0 rows" and support.nth(written.out, 3):find("^b: unreadable: ") ~= nil,
    table.concat(written.out, "|"))
  -- Any name: the header decides, not the extension.
  assert(Fs.write(dir .. "/plain", assert(Fs.read(path))))
  code, written = run(dir, { "SELECT count(*) FROM names", dir .. "/plain" })
  assert(code == 0 and written.out[2] == "2", table.concat(written.err, "|"))
  -- A database joins no data file and takes nothing a data file takes.
  for _, words in ipairs({
      { "SELECT 1", path, dir .. "/accounts.json" },
      { "SELECT 1", "s=" .. path },
      { "SELECT 1", path, "--as", "json" },
      { "SELECT 1", path, "SESSIONS=" .. path },
  }) do
    code, written = run(dir, words)
    assert(code == 2 and support.nth(written.err, 1):find(path .. " is a SQLite database, which ", 1, true) ~= nil and
        support.nth(written.err, 1):find("; give it alone", 1, true) ~= nil, written.err[1])
  end
  -- A `.db` that is not one says so; a missing one fails as a missing file.
  assert(Fs.write(dir .. "/fake.db", "hello"))
  code, written = run(dir, { "SELECT 1", dir .. "/fake.db" })
  assert(code == 2 and support.nth(written.err, 1):find("unknown extension .db", 1, true) ~= nil and
      support.nth(written.err, 1):find("does not open with its header", 1, true) ~= nil, written.err[1])
  code, written = run(dir, { "SELECT 1", dir .. "/none.db" })
  assert(code == 5 and support.nth(written.err, 1):find("none.db: No such file", 1, true) ~= nil, written.err[1])
  assert(Fs.remove_tree(dir))
end

--- A line with no file asks the directory's build: its cosmic.db, or with
--- `--build` its build.db; where there is no cosmic.db, none.
local function test_no_file_asks_the_directorys_build()
  local root = support.sql_project()
  assert(assert(sql.source(root, false)).path == support.build_dir(root) .. "/cosmic.db")
  assert(assert(sql.source(root, true)).path == support.build_dir(root) .. "/build.db")
  assert(Fs.remove(support.build_dir(root) .. "/cosmic.db"))
  local none, why = sql.source(root, false)
  assert(none == nil and why:find("name a file to ask", 1, true) ~= nil, why)
  assert(Fs.remove_tree(root))
end
