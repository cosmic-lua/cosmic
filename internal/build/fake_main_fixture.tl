--- A fake main function for testing `Fake.build(dir, main)` (internal/build/fake_main_test.tl). Prints what
--- [`Fake.given`] reads (or "none"), then its arguments joined by spaces, and exits with status 3.

local Fake = require("cosmic.fake")

local function main(argv: {string}): integer
  print(Fake.given() or "none")
  print(table.concat(argv, " "))
  return 3
end

return main
