--- Worked examples for [`cosmic.csv.file`], shown by `cosmic docs` and run by
--- `cosmic test`.

local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")

local Example = {} -- checked: literal_needs_type

--- `read` gives a file's records, and names the file where it is not CSV.
function Example.read()
  local path = Fs.join(assert(Fs.mkdtemp("csv-")), "people.csv")
  assert(Fs.write(path, 'id,name\n1,"Smith, Ann"\n'))
  local records = CsvFile.read(path)!
  assert(#records == 2 and records[2]![2] == "Smith, Ann")
  assert(Fs.write(path, 'id,name\n1,"Smith'))
  local _, why = CsvFile.read(path)
  assert(tostring(why):find(path, 1, true) ~= nil)
end

--- `load` copies CSV into a table, in C, and types plain numbers, so a
--- query compares them as numbers.
function Example.load()
  local db = assert(Sqlite.memory())
  local loaded = assert(CsvFile.load(db, "sales", { text = "city,amount\nParis,120\nLagos,95.5\n" }))
  assert(loaded.count == 2)
  local rows = assert(db:rows("SELECT city FROM sales WHERE amount > 100"))
  local paris = assert(rows[1])
  assert(#rows == 1 and paris:text(1) == "Paris")
  assert(db:close())
end

return Example -- checked: export_not_declared
