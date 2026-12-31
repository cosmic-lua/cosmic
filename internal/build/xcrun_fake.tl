--- The developer directory's tool of cosmic/child_seatbelt_test.tl: prints each word it was given on a line of its
--- own, then the SDKROOT it was started with.

local Steps = require("cosmic.fake.steps")

local function main(argv: {string}): integer
  for _, word in ipairs(argv) do
    local _ = Steps.print(word)
  end
  return Steps.env_of("SDKROOT") or 0
end

return main
