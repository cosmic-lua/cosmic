--- Proves a text larger than the reader's tape decodes as its parts do alone. The reader (core/jsontape.wuffs) stops when its
--- tape of tokens is full and goes on from there, so what stands at the tape's end is what these move about.

local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{}

--- The bytes of a text many times what one tape of tokens holds.
local LARGE <const> = 260 * 1024
--- The bytes of a string or a run of space that is long.
local LONG <const> = 40 * 1024
--- As many elements `0`, two words of the tape each, leave the last few of the first tape's 2048 words.
local FIRST_TAPE <const> = 1010

--- Where `a` and `b` first differ, or nil: in kind, in integer or float, in the mark of an array, in length or in a member.
local function difference(a: Json.Value?, b: Json.Value?, at: string): string?
  if type(a) ~= type(b) then return at .. ": " .. type(a) .. " and " .. type(b) end
  if a is number and b is number then
    if math.type(a) ~= math.type(b) or a ~= b then
      return at .. ": " .. tostring(a) .. " and " .. tostring(b)
    end
    return nil
  end
  local xs, ys = Json.array_of(a), Json.array_of(b)
  if (xs == nil) ~= (ys == nil) then return at .. ": an array and none" end
  if xs ~= nil and ys ~= nil then
    if #xs ~= #ys then return at .. ": lengths " .. tostring(#xs) .. " and " .. tostring(#ys) end
    for i = 1, #xs do
      local found = difference(xs[i], ys[i], at .. "/" .. tostring(i - 1))
      if found ~= nil then return found end
    end
    return nil
  end
  local os, ps = Json.object_of(a), Json.object_of(b)
  if os ~= nil and ps ~= nil then
    for key, value in pairs(os) do
      local found = difference(value, ps[key], at .. "/" .. key)
      if found ~= nil then return found end
    end
    for key in pairs(ps) do
      if os[key] == nil then return at .. "/" .. key .. ": missing" end
    end
    return nil
  end
  if a ~= b and tostring(a) ~= tostring(b) then
    return at .. ": " .. tostring(a) .. " and " .. tostring(b)
  end
  return nil
end

--- What is read in each way.
local WAYS <const>: {Json.DecodeOptions} = {
  {}, { lone_surrogates = true }, { null_value = Json.null }, { null_value = Json.null, big_numbers = true },
  { lone_surrogates = true, duplicate_keys = true }, { json5 = true },
}

--- Why `text`, which decodes alone in the way `way`, does not decode the same after `before` elements of an array, or nil.
local function moved(text: string, before: integer, way: Json.DecodeOptions): string?
  local alone, trouble = Json.decode(text, way)
  if alone == Json.null and way.null_value == nil then alone = nil end
  assert(trouble == nil, tostring(trouble))
  local value, why = Json.decode("[" .. ("0,"):rep(before) .. text .. ",7]", way)
  local list = Json.array_of(value)
  if list == nil then return "after " .. tostring(before) .. ": " .. tostring(why) end
  if list[before + 2] ~= 7 then
    return "after " .. tostring(before) .. ": the element after it is lost"
  end
  local found = difference(list[before + 1], alone, "")
  return if found ~= nil then "after " .. tostring(before) .. ": " .. found else nil end
end

--- `item`, whose `%d` is its number, as many times as makes `bytes` bytes, commas between.
local function many(item: string, bytes: integer): string
  local parts: mut {string} = {}
  local length = 0
  while length < bytes do
    local part = item:gsub("%%d", tostring(#parts))
    parts[#parts + 1] = part
    length = length + #part + 1
  end
  return table.concat(parts, ",")
end

local ROW <const> = '\n {"id": %d, "s": "a,]}[{\\"\\\\", "l": [1, [2.5, null], {}], "\\u00e9": "\\ud83d\\ude00", "n": null}'

local function test_each_token_reads_at_the_end_of_a_tape()
  for _, text in ipairs({
      "1", "-1", "2.5", "-1e-7", "18446744073709551616", "0.18446744073709551616", "true", "false", "null", '""', '"a"', '"a\\n"',
      "[]", "{}", '{"a":1}', '{"a\\u0062":null,"c":[2.5,{"d":"e"}]}', "[[[[[[]]]]]]", '{"a":{"b":{"c":{}}}}',
  }) do
    for before = FIRST_TAPE, FIRST_TAPE + 16 do
      for i, way in ipairs(WAYS) do
        local why = moved(text, before, way)
        assert(why == nil, ("%s, way %d: %s"):format(text, i, tostring(why)))
      end
    end
  end
  for before = FIRST_TAPE, FIRST_TAPE + 16 do
    for _, text in ipairs({ "+.5", "0x1F", "{a:'b',$c:-0x20,}", "[1,]", "Infinity" }) do
      local why = moved(text, before, { json5 = true })
      assert(why == nil, ("%s: %s"):format(text, tostring(why)))
    end
  end
end

local function test_a_large_text_reads_as_its_elements_do()
  local count = 3000
  local rows: mut {string} = {}
  local members: mut {string} = {}
  for i = 1, count do
    local row = ROW:gsub("%%d", tostring(i))
    rows[#rows + 1] = row
    members[#members + 1] = '"k' .. tostring(i) .. '\\n" :' .. row
  end
  local list = assert(Json.decode_array("[" .. table.concat(rows, ",") .. "]"))
  local object = assert(Json.decode_object("{" .. table.concat(members, " , ") .. "}"))
  assert(#list == count)
  for i, row in ipairs(rows) do
    local alone = Json.decode(row)
    local found = difference(list[i], alone, "/" .. tostring(i - 1)) or
      difference(object["k" .. tostring(i) .. "\n"], alone, "/k" .. tostring(i))
    assert(found == nil, tostring(found))
  end
end

local function test_what_is_long_reads_whole()
  local space = (" "):rep(LONG)
  local x = ("x"):rep(LARGE)
  local list = assert(Json.decode_array("[" .. space .. '"' .. x .. '"' .. space .. "," .. space .. '"' .. ("\\\\\\n"):rep(LONG) ..
      '",0.' .. ("1"):rep(LONG) .. ',{"\\u0061' .. x .. '":1}' .. space .. "]"))
  assert(list[1] == x and list[2] == ("\\\n"):rep(LONG) and list[3] == 1 / 9 and Json.object_of(list[4])!["a" .. x] == 1)
end

--- What is refused far into a text is refused at its place there.
local function test_a_large_text_is_refused_at_its_place()
  local rows = many(ROW:gsub("\n", " "), LARGE)
  for last, place in pairs({
      [""] = 0, ["}"] = 0, [",]"] = 0, [",,1]"] = 1, [",nul]"] = 1, [",01]"] = 1, [',"\n"]'] = 2, [',"\xff"]'] = 2, [",[1}"] = 3,
      ["] 1"] = 2, [',{"a" 1}]'] = 6, [",{1:2}]"] = 2, ["," .. ("1"):rep(LONG) .. "x]"] = 1,
      [',"\\ud83d"]'] = 2, [",1e999]"] = 1,
  }) do
    local value, why = Json.decode("[" .. rows .. last)
    assert(value == nil, last:sub(1, 20) .. " read")
    local want = "line 1, column " .. tostring(#rows + 2 + place) .. ":"
    assert(tostring(why):find(want, 1, true) ~= nil, last:sub(1, 20) .. ": " .. tostring(why) .. ", not at " .. want)
  end
end

--- A selection, and `format`, go on at the next tape as `decode` does.
local function test_a_selection_and_a_format_cross_tapes()
  for before = FIRST_TAPE, FIRST_TAPE + 16 do
    local text = "[" .. ("0,"):rep(before) .. '{"a":[1.50,{"b\\n":"c"},null],"d":{"e":[[]],"f":2}},18446744073709551616]'
    assert(Json.format(text) == text)
    local picked = Json.array_of(assert(Json.decode_array(text, { only = { { before + 1, "a", 2 }, { before + 1, "d", "f" } } }))[before + 1])
    assert(picked == nil)
    local row = Json.object_of(assert(Json.decode_array(text, { only = { { before + 1, "d", "f" } } }))[before + 1])
    assert(row ~= nil and row["a"] == nil and Json.object_of(row["d"])!["f"] == 2)
  end
end

--- Nothing the size of the text is held to check it.
local function test_a_large_text_is_checked_in_little_memory()
  local text = "[" .. many(ROW, LARGE) .. "]"
  assert(Json.check(text, { duplicate_keys = true }))
  collectgarbage()
  collectgarbage("stop")
  local before = collectgarbage("count")
  assert(Json.check(text, { duplicate_keys = true }))
  local grown = collectgarbage("count") - before
  collectgarbage("restart")
  assert(grown < 64, ("a check took %d KB"):format(math.floor(grown)))
end

--- One comma to a byte is no JSON, and gets no table with room for as many elements.
local function test_commas_alone_take_little_memory()
  local first = '"' .. ("x"):rep(LONG) .. '"'
  for what, text in pairs({
      ["an object"] = '{"a":' .. first .. (","):rep(LARGE) .. "}",
      ["an array"] = "[" .. first .. (","):rep(LARGE) .. "]",
  }) do
    collectgarbage()
    collectgarbage("stop")
    local before = collectgarbage("count")
    local value = Json.decode(text)
    local grown = (collectgarbage("count") - before) * 1024
    collectgarbage("restart")
    assert(value == nil, what .. " read")
    assert(grown < 8 * #text, ("%s of %d bytes took %d"):format(what, #text, math.floor(grown)))
  end
end

local function test_large_records_read_as_they_do_alone()
  local rows = "[" .. many(ROW:gsub("\n", " "), LARGE) .. "]"
  local values = assert(Json.decode_lines(rows .. "\n1\n" .. rows .. "\n"))
  assert(#values == 3 and values[2] == 1)
  local alone = Json.decode(rows)
  for _, i in ipairs({ 1, 3 }) do
    local found = difference(values[i], alone, "")
    assert(found == nil, tostring(found))
  end
  local none, why = Json.decode_lines(rows .. "\n" .. rows .. "]")
  assert(none == nil and tostring(why):find("line 2, column " .. tostring(#rows + 1), 1, true) ~= nil, tostring(why))
end

local function test_a_key_twice_is_found_across_a_large_object()
  local members = many('"k%d":null', LARGE)
  local large = "[" .. many("%d", LONG) .. "]"
  for what, last in pairs({ ["small"] = "1", ["null"] = "null", ["large"] = large,
      ["null before a long space"] = "null" .. (" "):rep(LONG) }) do
    local text = '{"a":null,' .. members .. ',"\\u0061":' .. last .. "}"
    assert(Json.decode(text, { duplicate_keys = true }) ~= nil, what)
    local value, why = Json.decode(text)
    assert(value == nil and tostring(why):find('duplicate key at line 1, column %d+ %(pointer "/a"%)') ~= nil,
      what .. ": " .. tostring(why))
  end
end

local function test_the_depth_limit_holds_in_a_large_text()
  local rows = many("[[%d]]", LARGE)
  for levels = 1, 40, 3 do
    local text = ("["):rep(levels) .. rows .. ("]"):rep(levels)
    local value, why = Json.decode(text, { max_depth = levels + 2 })
    assert(value ~= nil, tostring(why))
    local deep, refusal = Json.decode(text, { max_depth = levels + 1 })
    local numbers = ("["):rep(levels) .. many("%d", LARGE) .. ("]"):rep(levels)
    assert(Json.decode(numbers, { max_depth = levels }) ~= nil, "numbers at the limit")
    assert(levels == 1 or Json.decode(numbers, { max_depth = levels - 1 }) == nil, "numbers past the limit")
    assert(deep == nil and tostring(refusal):find("nests deeper than " .. tostring(levels + 1), 1, true) ~= nil,
      tostring(refusal))
  end
end

--- A value drawn deep and wide, of every kind of token.
local function gen_value(src: Fuzz.Source): string
  local small: {string} = { "1", "null", "-2.5e3", '""', '"a\\\\"', '"\\"]"', "[]", "{}", " true ", "false",
    '"\xc3\xa9\\u00e9"', "18446744073709551616", "\n0.1", "[1,[2],3]", '{"a":[{}]}' }
  local text = Fuzz.pick(src, small)
  for _ = 1, src:int(1, 12) do
    local other = Fuzz.pick(src, small)
    text = Fuzz.pick(src, { "[" .. text .. "," .. other .. "]", "[" .. other .. " , " .. text .. "]", '{"a":' .. text .. "}",
      '{"b\\n":' .. other .. ',"":' .. text .. "}", "[" .. text .. "]" })
  end
  return text
end

local function fuzz_a_value_reads_the_same_at_the_end_of_a_tape(): Fuzz.Target
  return Fuzz.target({
    name = "json across tapes",
    gen = gen_value,
    check = function(input: string): boolean, string
      for i, way in ipairs(WAYS) do
        local why = moved(input, FIRST_TAPE - #input % 40, way)
        if why ~= nil then return false, ("way %d: %s"):format(i, why) end
      end
      -- With one byte taken out or put in, it is refused after the tape as alone, unless the text around it lets it be.
      local at = #input // 2 + 1
      for _, broken in ipairs({ input:sub(1, at - 1) .. input:sub(at + 1), input:sub(1, at) .. "]" .. input:sub(at + 1) }) do
        local alone = Json.decode(broken)
        local long, trouble = Json.decode("[" .. ("0,"):rep(FIRST_TAPE) .. broken .. "]")
        local short, trouble_short = Json.decode("[" .. ("0,"):rep(3) .. broken .. "]")
        if (long == nil) ~= (short == nil) or (alone ~= nil and long == nil) then
          return false, "one byte off: " .. tostring(trouble) .. " and " .. tostring(trouble_short)
        end
      end
      return true, ""
    end,
  })
end
