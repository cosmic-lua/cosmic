--- [`internal.build.test_coverage`]: the rows of `coverage` a run writes.

local Sqlite = require("cosmic.sqlite")
local CpuTime = require("lang.cpu_time")
local work = require("internal.build.work")
local TestCoverage = require("internal.build.test_coverage")

--- A working database holding the executable lines `1..lines` of one module, and the module's hits of every other
--- line of them and of two lines it does not have.
local function coverage_of(lines: integer): Sqlite.Handle, {string:{integer:boolean}}
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  local numbers: mut {string} = {}
  local hit: mut {integer:boolean} = { [lines + 1] = true, [lines + 7] = true }
  for line = 1, lines do
    numbers[line] = tostring(line)
    if line % 2 == 1 then hit[line] = true end
  end
  assert(db:run("INSERT INTO executable (source_hash, lines) VALUES ('h', ?1)",
    { { text = table.concat(numbers, " ") } }))
  return db, { ["internal.build.lib"] = hit }
end

--- Writes the coverage of [`coverage_of`]'s module for the run `run`, returning the lines hit and the lines written.
local function write_module(db: Sqlite.Handle, hits: {string:{integer:boolean}}, run: integer): integer, integer
  local wrote = assert(TestCoverage.write_module_coverage(db,
    function(visit: function(string, string): boolean, string): boolean, string
      return visit("internal.build.lib", "h")
    end,
    function(path: string): string return path .. ": its lines are not kept" end, hits, run))
  return wrote.hit, wrote.lines
end

--- A module's coverage, spread by the view, is a row for each executable line, hit where a test hit it, and the counts returned are of
--- those rows: a line hit that the module does not have is no row and is not counted.
local function test_a_modules_coverage_counts_the_rows_written_and_those_hit()
  local db, hits = coverage_of(9)
  assert(db:exec("INSERT INTO coverage_modules (ran_at_ns, path, lines, hit) " ..
      "VALUES (7, 'core/a.c', '1', CAST('1' AS BLOB)), (6, 'internal.build.lib', '1', CAST('1' AS BLOB))"))
  local hit, lines = write_module(db, hits, 7)
  assert(hit == 5 and lines == 9, tostring(hit) .. " of " .. tostring(lines))
  local rows = assert(assert(db:rows(
    "SELECT count(*), sum(hit), group_concat(line, ' ') FROM coverage WHERE ran_at_ns = 7 AND path = 'internal.build.lib' AND hit = 1"))[1]):as_texts()
  assert(rows[1] == "5" and rows[2] == "5" and rows[3] == "1 3 5 7 9", table.concat(rows, "|"))
  assert(db:close())
end

--- A module whose lines are not kept is read first by `ensure`; one `ensure` cannot read stops the write with its
--- reason, and one with no executable line has no row.
local function test_a_module_not_kept_is_read_first()
  local db, hits = coverage_of(3)
  local asked: mut {string} = {}
  local function write(hash: string, ensure: function(string): string): (TestCoverage.Written?, string)
    return TestCoverage.write_module_coverage(db,
      function(visit: function(string, string): boolean, string): boolean, string
        return visit("internal.build.lib", hash)
      end, ensure, hits, 1)
  end
  local wrote = assert(write("new", function(path: string): string
    asked[#asked + 1] = path
    assert(db:exec("INSERT INTO executable (source_hash, lines) VALUES ('new', '1 2')"))
    return ""
  end))
  assert(wrote.hit == 1 and wrote.lines == 2 and asked[1] == "internal.build.lib")
  local none, why = write("unread", function(_: string): string return "no such file" end)
  assert(none == nil and why == "no such file", why)
  assert(db:exec("DELETE FROM coverage_modules; INSERT INTO executable (source_hash, lines) VALUES ('empty', '')"))
  local empty = assert(write("empty", function(path: string): string return path end))
  assert(empty.lines == 0 and #assert(db:rows("SELECT path FROM coverage_modules")) == 0)
  assert(db:close())
end

--- Four times the lines of a module cost about four times the time to write, and not sixteen: counting the lines hit
--- by spreading the module's lines again for each of them did.
local function test_four_times_a_modules_lines_cost_about_four_times_to_write()
  local small, small_hits = coverage_of(1000)
  local large, large_hits = coverage_of(4000)
  local run = 0
  local ok, why = CpuTime.within(function()
    run = run + 1
    local _, _ = write_module(small, small_hits, run)
  end, function()
    run = run + 1
    local _, _ = write_module(large, large_hits, run)
  end, 10)
  assert(ok, "four times the lines " .. why)
  assert(small:close())
  assert(large:close())
end
