--- Worked examples for [`cosmic.measure`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Measure = require("cosmic.measure")
local Sqlite = require("cosmic.sqlite")

local record Example
end

--- What a program did, asked for in SQL: its own `parse`, and the statement that the library told of.
function Example.begin()
  local tmp = Fs.mkdtemp("cosmic-measure-example-")!
  Measure.begin(tmp .. "/app.db")!

  do
    local notes <close> = Sqlite.memory()!
    notes:exec("CREATE TABLE note (body TEXT)")!
    for _, body in ipairs({ "milk", "bread" }) do
      local _ <close> = Measure.span("parse")
      notes:run("INSERT INTO note VALUES (?1)", { body:upper() })!
    end
  end
  Measure.stop()

  do
    local kept <close> = Sqlite.open(tmp .. "/app.db")!
    for _, row in ipairs(kept:rows("SELECT kind, name, count FROM summary ORDER BY kind")!) do
      -- span  parse  2
      -- sql  INSERT INTO note VALUES (?1)  2
      print(("%s  %s  %d"):format(row:text(1), row:text(2), row:integer(3)))
    end
  end
  Fs.remove_tree(tmp)!
end

return Example
