--- Worked examples for [`ledger`].
local ledger = require("ledger")

local record Example
end

--- Read a file's text, and sum it by month.
function Example.summarize()
  local parsed = assert(ledger.parse("when,amount,category,note\n2026-01-31T23:30:00-05:00,12.50,food,\n"))
  local report = assert(ledger.summarize(parsed.transactions, { zone = "America/New_York" }))
  local first = assert(report.months[1])
  print(first.month, first.total_cents) -- 2026-01	1250
end

return Example
