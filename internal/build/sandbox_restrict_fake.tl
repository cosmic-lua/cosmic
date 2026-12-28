--- Test fake for cosmic/sandbox_restrict_test.tl: a [`cosmic.fake`] main started by a restricted child. Its first
--- argument names the case, and the remaining arguments are passed to that case.

local Fs = require("cosmic.fs")
local Steps = require("cosmic.fake.steps")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")

--- Test cases, each receiving the arguments after its name.
local cases: {string:function({string}): integer} = {
  print = function(words: {string}): integer
    return Steps.print(table.concat(words, " ")) or 0
  end,
  -- Sends signal `words[1]` to itself.
  signal = function(words: {string}): integer return Steps.signal(words[1]!) or 0 end,
  ["sleep-forever"] = function(_: {string}): integer return Steps.sleep_forever() end,
  -- Prints its PR_GET_MDWE bits, inherited from the parent process.
  mdwe = function(_: {string}): integer
    local bits, why = process.mdwe()
    return Steps.print(if bits ~= nil then tostring(bits) else "none: " .. why end) or 0
  end,
  -- Changes to `words[1]`, restricts itself to `words[2]` (`rwc`) and the relative grant `words[3]` (`r`), and prints
  -- `restrict=<done> <why>`. This tests the kernel's restriction directly, because [`Sandbox.restrict`] makes every
  -- path absolute first. If the restriction succeeds, prints the contents of `words[4]`.
  ["restrict-relative"] = function(words: {string}): integer
    local moved, moved_why = sys.chdir(words[1]!)
    if not moved then return Steps.fail("chdir", moved_why) end
    local done, why = process.restrict_self({ grants = { { path = words[2]!, access = "rwc" },
      { path = words[3]!, access = "r" } }, promises = {}, rlimits = {} }, {})
    local said = Steps.print("restrict=" .. tostring(done) .. " " .. tostring(why))
    if said ~= nil or not done then return said or 0 end
    return Steps.cat(words[4]!) or 0
  end,
  -- Like "restrict-relative", then prints `<path>=read` or `<path>=refused` for each path from `words[4]` onward.
  ["restrict-reads"] = function(words: {string}): integer
    local moved, moved_why = sys.chdir(words[1]!)
    if not moved then return Steps.fail("chdir", moved_why) end
    local done, why = process.restrict_self({ grants = { { path = words[2]!, access = "rwc" },
      { path = words[3]!, access = "r" } }, promises = {}, rlimits = {} }, {})
    local said = Steps.print("restrict=" .. tostring(done) .. " " .. tostring(why))
    if said ~= nil or not done then return said or 0 end
    for k = 4, #words do
      local text, _ = Fs.read(words[k]!)
      said = Steps.print(words[k]! .. "=" .. (if text ~= nil then "read" else "refused" end))
      if said ~= nil then return said end
    end
    return 0
  end,
  swap = function(words: {string}): integer
    return Steps.swap(words[1]!, words[2]!, words[3]!, words[4]!, { rests = true })
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("sandbox restrict fake", cases, argv)
end

return main
