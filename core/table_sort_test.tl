--- `table.sort` without an order function: a list of strings, or of integers, is sorted apart from its table
--- (patch/lua/85-sort-plain.txt) and comes out as `<` orders it, which a sort by a function still asks.

local Bench = require("cosmic.bench")
local Rand = require("cosmic.rand")

--- Checks that `list` sorts as it does by a function that asks `<`.
local function sorts_strings(list: {string})
  local plain, asked: mut {string}, mut {string} = {}, {}
  for _, text in ipairs(list) do
    plain[#plain + 1] = text
    asked[#asked + 1] = text
  end
  table.sort(plain)
  table.sort(asked, function(x: string, y: string): boolean return x < y end)
  assert(#plain == #list)
  for i, text in ipairs(asked) do assert(plain[i] == text, ("%q is at %d, not %q"):format(tostring(plain[i]), i, text)) end
end

local function sorts_integers(list: {integer})
  local plain, asked: mut {integer}, mut {integer} = {}, {}
  for _, n in ipairs(list) do
    plain[#plain + 1] = n
    asked[#asked + 1] = n
  end
  table.sort(plain)
  table.sort(asked, function(x: integer, y: integer): boolean return x < y end)
  assert(#plain == #list)
  for i, n in ipairs(asked) do assert(plain[i] == n, ("%s is at %d, not %d"):format(tostring(plain[i]), i, n)) end
end

local function test_strings_sort_as_they_compare()
  local source = Rand.new(7)
  -- Few letters, a zero byte and a byte past 127 among them, make many equal starts and equal texts.
  local letters = { "a", "b", "\0", "\255", "Z" }
  for _, start in ipairs({ "", "a", "src/the/same/start/" }) do
    for size = 0, 130 do
      local list: mut {string} = {}
      for _ = 1, size do
        local text = start
        for _ = 1, source:int(0, 12) do text = text .. letters[source:int(1, #letters)]! end
        list[#list + 1] = text
      end
      sorts_strings(list)
    end
  end
end

local function test_integers_sort_as_they_compare()
  local source = Rand.new(8)
  for size = 0, 130 do
    local list: mut {integer} = { math.maxinteger, math.mininteger, 0, -1 }
    for _ = 1, size do list[#list + 1] = source:int(-50, 50) end
    sorts_integers(list)
  end
end

local function test_a_sorted_and_a_turned_list()
  local up, down: mut {integer}, mut {integer} = {}, {}
  for i = 1, 1000 do
    up[#up + 1] = i
    down[#down + 1] = 1001 - i
  end
  sorts_integers(up)
  sorts_integers(down)
end

local function test_a_mixed_list_sorts_or_fails_as_it_compares()
  local numbers: mut {number} = {}
  for i = 1, 40 do numbers[#numbers + 1] = if i % 2 == 0 then 41 - i else (41 - i) + 0.5 end end
  table.sort(numbers)
  for i = 2, #numbers do assert(numbers[i - 1]! <= numbers[i]!) end
  -- The checker refuses such a call, and text that is loaded is not checked.
  local mixed = assert(load([[
    local list = {}
    for i = 1, 40 do list[i] = i end
    list[41] = "text"
    table.sort(list)
  ]], "=mixed"))
  local ok, why = pcall(mixed)
  assert(not ok and tostring(why):find("attempt to compare", 1, true) ~= nil, tostring(why))
end

local function names(): {string}
  local source = Rand.new(1)
  local list: mut {string} = {}
  for _ = 1, 1000 do list[#list + 1] = ("src/file_%d.txt"):format(source:int(1, 1000000)) end
  return list
end

local function bench_sort_1000_names(b: Bench.B)
  local list = names()
  b.reset()
  for _ = 1, b.n do
    local copy: mut {string} = table.move(list, 1, #list, 1, {})
    table.sort(copy)
  end
end

local function bench_sort_1000_integers(b: Bench.B)
  local source = Rand.new(1)
  local list: mut {integer} = {}
  for _ = 1, 1000 do list[#list + 1] = source:int(1, 1000000) end
  b.reset()
  for _ = 1, b.n do
    local copy: mut {integer} = table.move(list, 1, #list, 1, {})
    table.sort(copy)
  end
end

local function bench_sort_20_names(b: Bench.B)
  local list = names()
  b.reset()
  for _ = 1, b.n do
    local copy: mut {string} = {}
    for i = 1, 20 do copy[#copy + 1] = list[i]! end
    table.sort(copy)
  end
end

local function bench_sort_5_names(b: Bench.B)
  for _ = 1, b.n do
    local copy: mut {string} = { "host", "accept", "date", "etag", "age" }
    table.sort(copy)
  end
end

local function bench_sort_1000_names_by_function(b: Bench.B)
  local list = names()
  b.reset()
  for _ = 1, b.n do
    local copy: mut {string} = table.move(list, 1, #list, 1, {})
    table.sort(copy, function(x: string, y: string): boolean return x < y end)
  end
end
