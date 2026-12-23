local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "eval/testdata/", letters = "r" } } }

--- The answer kept for the task `shop-uses` is what the shop's source says: a change that moves a line of the shop, its
--- answer left behind, would fail every right run of a paid round.
local function test_the_answer_of_shop_uses_names_the_shops_calls()
  local calls: mut {string} = {}
  for _, path in ipairs(assert(Fs.walk("eval/testdata/shop"))) do
    local text = if path:match("%.tl$") ~= nil then assert(Fs.read("eval/testdata/shop/" .. path)) else "" end
    local alias = text:match('local (%w+) = require%("money"%)')
    if alias ~= nil then
      local n = 0
      for line in text:gmatch("([^\n]*)\n") do
        n = n + 1
        if line:match("^%s*%-%-") == nil and line:find("%f[%w]" .. alias .. "%.format%(") ~= nil then
          calls[#calls + 1] = path .. ":" .. tostring(n)
        end
      end
    end
  end
  table.sort(calls)
  local kept = assert(Fs.read("eval/testdata/files/shop-uses/answer.txt"))
  assert(table.concat(calls, "\n") .. "\n" == kept, "the shop calls Money.format at: " .. table.concat(calls, " "))
end
