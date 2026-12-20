--- The fake of cosmic/sandbox_restrict_test.tl, a [`cosmic.fake`] main
--- that a restricted child starts. Its first argument names the case and
--- the rest are that case's words.

local Steps = require("cosmic.fake.steps")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")

--- Each case, handed the words past its name.
local cases: {string:function({string}): integer} = {
  print = function(words: {string}): integer
    return Steps.print(table.concat(words, " ")) or 0
  end,
  -- Sends signal `words[1]` to itself.
  signal = function(words: {string}): integer return Steps.signal(words[1]!) or 0 end,
  ["sleep-forever"] = function(_: {string}): integer return Steps.sleep_forever() end,
  -- Its PR_GET_MDWE bits, which it has from the process that started it.
  mdwe = function(_: {string}): integer
    local bits, why = process.mdwe()
    return Steps.print(if bits ~= nil then tostring(bits) else "none: " .. why end) or 0
  end,
  -- In directory `words[1]`, restricts itself to `words[2]` with `rwc` and the relative grant `words[3]` with `r`
  -- (the kernel's restriction itself: [`Sandbox.restrict`] names every path absolute first), and says
  -- `restrict=<done> <why>`; where it held, cats `words[4]`.
  ["restrict-relative"] = function(words: {string}): integer
    local moved, moved_why = sys.chdir(words[1]!)
    if not moved then return Steps.fail("chdir", moved_why) end
    local done, why = process.restrict_self({ grants = { { path = words[2]!, access = "rwc" },
      { path = words[3]!, access = "r" } }, promises = {}, rlimits = {} }, {})
    local said = Steps.print("restrict=" .. tostring(done) .. " " .. tostring(why))
    if said ~= nil or not done then return said or 0 end
    return Steps.cat(words[4]!) or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("sandbox restrict fake", cases, argv)
end

return main
