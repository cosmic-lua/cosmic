--- [`ledger`]: what is read, and what is refused.
local ledger = require("ledger")

local function test_a_bad_amount_is_skipped_by_its_line()
  local parsed = assert(ledger.parse("when,amount,category,note\n2026-01-01T00:00:00Z,1.234,a,\n2026-01-01T00:00:00Z,-3.5,a,\n"))
  assert(#parsed.skipped == 1 and assert(parsed.skipped[1]).line == 2)
  assert(#parsed.transactions == 1 and assert(parsed.transactions[1]).cents == -350)
end
