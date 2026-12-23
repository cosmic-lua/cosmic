--- Proves CsvFile.read reads a CSV file's records in one call, as Csv.decode reads its text, and names the file where the
--- file is missing or is not CSV.

local Csv = require("cosmic.csv")
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")

--- A file in a fresh directory holding `text`, by its path.
local function written(text: string): string
  local dir = Fs.mkdtemp("csv-read-")!
  local path = dir .. "/a.csv"
  assert(Fs.write(path, text))
  return path
end

local function test_read_gives_the_records_decode_gives()
  local text = 'id,name\n1,"Smith, Ann"\n'
  local records = CsvFile.read(written(text))!
  assert(#records == 2 and records[2][2] == "Smith, Ann")
  local tabbed = CsvFile.read(written("a\tb\n"), { delimiter = "\t" })!
  assert(#tabbed == 1 and tabbed[1][2] == "b")
end

local function test_read_names_the_file()
  local path = written('a,"b\n')
  local _, why = CsvFile.read(path)
  assert(why ~= nil and tostring(why):find(path, 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("line 1", 1, true) ~= nil, tostring(why))
  local _, missing = CsvFile.read(path .. ".gone")
  assert(missing ~= nil and missing.kind == "system", tostring(missing))
end
