--- The rows of a CSV text, for the tests of [`cosmic.csv`]. Test support.

local Csv = require("cosmic.csv")

local record csv_fixture
end

--- Returns the rows read by [`Csv.table`], or nil and an error message if parsing fails.
function csv_fixture.rows(text: string, opts?: Csv.Options): {{string:string}}?, string
  local made, why = Csv.table(text, opts)
  if made == nil then
    return nil, tostring(why)
  end
  return made.rows, ""
end

return csv_fixture
