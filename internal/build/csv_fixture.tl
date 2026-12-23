--- The rows of a CSV text, for the tests of [`cosmic.csv`]. Test support.

local Csv = require("cosmic.csv")

local record csv_fixture
end

--- The rows [`Csv.table`] reads, or nil and why.
function csv_fixture.rows(text: string, opts?: Csv.Options): {{string:string}}?, string
  local made, why = Csv.table(text, opts)
  if made == nil then
    return nil, tostring(why)
  end
  return made.rows, ""
end

return csv_fixture
