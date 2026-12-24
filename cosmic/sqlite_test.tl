--- Benches of cosmic.sqlite in memory: one insert of three values, one select by key (rows, one, a statement's one,
--- a query read once), and 1000 rows read. The
--- module's behavior is tested where it is used (cosmic/store_*_test.tl, cosmic/web/session/sqlite_test.tl).
local Bench = require("cosmic.bench")
local Sqlite = require("cosmic.sqlite")

--- A database in memory with an empty table `w` and a table `t` of `rows` rows.
local function database(rows: integer): Sqlite.Handle
  local db = assert(Sqlite.memory())
  assert(db:exec("create table t (id integer primary key, name text, score real)"))
  assert(db:exec("create table w (id integer primary key, name text, score real)"))
  for i = 1, rows do
    assert(db:run("insert into t (id, name, score) values (?, ?, ?)",
      { { integer = i }, { text = "name" .. tostring(i) }, { number = i / 3 } }))
  end
  return db
end

local function bench_run_insert(b: Bench.B)
  local db = database(0)
  b.reset()
  for i = 1, b.n do
    assert(db:run("insert into w (id, name, score) values (?, ?, ?)",
      { { integer = i }, { text = "name" }, { number = 1.5 } }))
  end
end

local function bench_run_insert_plain(b: Bench.B)
  local db = database(0)
  b.reset()
  for i = 1, b.n do
    assert(db:run("insert into w (id, name, score) values (?, ?, ?)", { i, "name", 1.5 }))
  end
end

local function bench_rows_by_key(b: Bench.B)
  local db = database(1000)
  b.reset()
  for i = 1, b.n do
    local rows = assert(db:rows("select name, score from t where id = ?", { { integer = i % 1000 + 1 } }))
    assert(#rows == 1)
  end
end

local function bench_one_by_key(b: Bench.B)
  local db = database(1000)
  b.reset()
  for i = 1, b.n do
    local row = assert(db:one("select name, score from t where id = ?", { { integer = i % 1000 + 1 } }))
    assert(row:count() == 2)
  end
end

--- More statements in turn than a small program writes, all kept by the handle.
local function bench_one_of_40_statements(b: Bench.B)
  local db = database(1000)
  local sqls: mut {string} = {}
  for k = 1, 40 do
    sqls[k] = ("select name, score from t where id = ? and %d > 0"):format(k)
  end
  b.reset()
  for i = 1, b.n do
    local row = assert(db:one(sqls[i % 40 + 1]!, { { integer = i % 1000 + 1 } }))
    assert(row:count() == 2)
  end
end

local function bench_statement_one_by_key(b: Bench.B)
  local db = database(1000)
  local statement <close> = assert(db:prepare("select name, score from t where id = ?"))
  b.reset()
  for i = 1, b.n do
    local row = assert(statement:one({ { integer = i % 1000 + 1 } }))
    assert(row:count() == 2)
  end
end

local function bench_query_one_by_key(b: Bench.B)
  local db = database(1000)
  b.reset()
  for i = 1, b.n do
    local q <close> = assert(db:query("select name, score from t where id = ?", { { integer = i % 1000 + 1 } }))
    local row, trouble = q:next()
    assert(row ~= nil, trouble)
    assert(row ~= false)
  end
end

local function bench_rows_1000(b: Bench.B)
  local db = database(1000)
  b.reset()
  for _ = 1, b.n do
    local rows = assert(db:rows("select id, name, score from t"))
    assert(#rows == 1000)
  end
end

local function bench_query_each_1000(b: Bench.B)
  local db = database(1000)
  b.reset()
  for _ = 1, b.n do
    local q = assert(db:query("select id, name, score from t"))
    local count = 0
    for row in q:each() do
      if row:integer(1) > 0 then count = count + 1 end
    end
    local _, _ = q:close()
    assert(count == 1000)
  end
end
