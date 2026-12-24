--- table.concat sizes its buffer from its strings' lengths when the
--- table has no metatable (patch/lua/41-tconcat-presize.txt): what it
--- returns and raises is what it did before, numbers, separators, ranges
--- and tables with an `__index` included.

--- Strings and numbers join with the separator, in any range.
local function test_concat_joins_strings_and_numbers()
  assert(table.concat({ "a", "bc", "def" }) == "abcdef")
  assert(table.concat({ "a", "bc", "def" }, ", ") == "a, bc, def")
  assert(table.concat({ 1, 2.5, "x", -1e300, math.mininteger }, "|") ==
    "1|2.5|x|-1e+300|" .. tostring(math.mininteger))
  assert(table.concat({ "a", "b", "c", "d" }, "-", 2, 3) == "b-c")
  assert(table.concat({ "a" }, "-", 2, 1) == "")
  assert(table.concat({}, "-") == "")
  local pieces: mut {string} = {}
  for i = 1, 40 do pieces[i] = string.rep(string.char(64 + i % 26), 70000 + i) end
  local joined = table.concat(pieces, "/")
  local want: mut {string} = {}
  for i, piece in ipairs(pieces) do
    want[#want + 1] = piece
    if i < #pieces then want[#want + 1] = "/" end
  end
  assert(#joined == 40 * 70000 + 820 + 39)
  assert(joined == table.concat(want))
end

--- Big strings and many numbers: the buffer starts at the strings' sum
--- and grows past it for the numbers' text.
local function test_concat_grows_past_the_strings_for_numbers()
  local big = string.rep("s", 1 << 16)
  local mixed: mut {string | number} = { big }
  local want: mut {string} = { big }
  for i = 1, 20000 do
    mixed[#mixed + 1] = i * 1000003
    want[#want + 1] = tostring(i * 1000003)
    if i % 5000 == 0 then
      mixed[#mixed + 1] = big
      want[#want + 1] = big
    end
  end
  assert(table.concat(mixed, ",") == table.concat(want, ","))
  local numbers: mut {integer} = {}
  for i = 1, 100000 do numbers[i] = i end
  local text = table.concat(numbers, ",")
  assert(text:sub(1, 8) == "1,2,3,4," and text:sub(-12) == "99999,100000", text:sub(-12))
end

--- Ranges at the integer's ends: one piece at the largest index, and a
--- range below zero.
local function test_concat_takes_ranges_at_the_integer_ends()
  local run = assert(load([[
    local t = { [math.maxinteger] = "top", [-2] = "a", [-1] = "b", [0] = "c" }
    return table.concat(t, ",", math.maxinteger, math.maxinteger), table.concat(t, ",", -2, 0)
  ]]))
  local top, low = run()
  assert(top == "top", tostring(top))
  assert(low == "a,b,c", tostring(low))
end

--- A piece that is neither a string nor a number raises as before,
--- naming its type and index, whether it comes first or after big pieces.
local function test_concat_refuses_a_value_that_is_no_string()
  local run = assert(load([[
    local big = string.rep("x", 1 << 17)
    local errors = {}
    for _, t in ipairs({ { true }, { big, big, {} }, { big, "a" } }) do
      local ok, err = pcall(table.concat, t, "", 1, 3)
      errors[#errors + 1] = (not ok) and tostring(err) or "joined"
    end
    return table.concat(errors, "\n")
  ]]))
  local said = tostring(run())
  local lines: mut {string} = {}
  for line in said:gmatch("[^\n]+") do lines[#lines + 1] = line end
  assert(#lines == 3, said)
  assert(lines[1]:find("invalid value (boolean) at index 1", 1, true) ~= nil, said)
  assert(lines[2]:find("invalid value (table) at index 3", 1, true) ~= nil, said)
  assert(lines[3]:find("invalid value (nil) at index 3", 1, true) ~= nil, said)
end

--- A table with a metatable is read through it, each index once.
local function test_concat_reads_through_index_once_each()
  local run = assert(load([[
    local reads = 0
    local t = setmetatable({}, { __index = function(_, i)
      reads = reads + 1
      return string.rep("p", 1000 * i)
    end })
    local joined = table.concat(t, ",", 1, 50)
    return reads, #joined
  ]]))
  local reads, length = run()
  assert(reads == 50, "read " .. tostring(reads) .. " times")
  assert(length == (1000 * 50 * 51) // 2 + 49, tostring(length))
end
