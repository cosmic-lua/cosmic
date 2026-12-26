--- Worked examples for [`cosmic.open`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other test.

local Open = require("cosmic.open")

local record Example
end

--- A rule is tried with no desktop: the text is what stands before and after the place of a press.
function Example.find()
  local rules: {Open.Rule} = {
    { match = [[#(\d+)]], site = "https://github.com/cosmic-lua/cosmic/pull/$1" },
    { match = [[error in (.+)$]], command = "grep -rn $1 src" },
  }
  local site = Open.find(rules, "landed in #68", "66 today")[1]
  assert(site ~= nil and site.kind == "site" and site.to == "https://github.com/cosmic-lua/cosmic/pull/6866")
  local line = Open.find(rules, "err", "or in the parser")[1]
  assert(line ~= nil and line.kind == "command" and line.to == "grep -rn 'the parser' src")
end

--- A rule that cannot be used says why.
function Example.check()
  local _, why = Open.check({ { match = [[#\d+]], site = "https://a.example/$1" } })
  assert(tostring(why) == [[open: rule 1, #\d+: match has no group 1]])
  -- So does a size of what `−` and `+` select.
  _, why = Open.check({}, { { name = "Pair", match = "(a" } })
  assert(tostring(why):find("open: size 1, Pair: ", 1, true) == 1)
end

return Example
