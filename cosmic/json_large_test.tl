--- Proves a large text, which decode reads a piece at a time, decodes as one read whole does: the same values, the same
--- refusals. A text with `hash_comments` is always read whole and, where it holds no `#`, says the same, so it is the
--- standard here.

local Array = require("cosmic.array")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{}

--- Past what core/json.c reads in pieces (LARGE_TEXT), and past what one piece holds (PIECE_MOST).
local LARGE <const> = 260 * 1024
local PAST_A_PIECE <const> = 40 * 1024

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

--- Options a large text is read in pieces under.
local WAYS <const>: {Json.DecodeOptions} = {
  {}, { lone_surrogates = true }, { null_value = Json.null }, { duplicate_keys = true }, { null_value = Json.null, big_numbers = true },
  { lone_surrogates = true, duplicate_keys = true, max_depth = 8 },
}

--- Why `text` does not decode in pieces as it does whole, read in the `i`th way, or nil; and whether it reads.
local function disagreement(text: string, i: integer): string?, boolean
  local way = Array.at(WAYS, i)
  local value, why = Json.decode(text, way)
  local expected, refusal = Json.decode(text, { null_value = way.null_value, duplicate_keys = way.duplicate_keys,
    big_numbers = way.big_numbers, lone_surrogates = way.lone_surrogates, max_depth = way.max_depth,
    hash_comments = true })
  if tostring(why) ~= tostring(refusal) then
    return ("way %d: %s, but whole %s"):format(i, tostring(why), tostring(refusal)), false
  end
  local found = difference(value, expected, "")
  if found ~= nil then return ("way %d: %s"):format(i, found), true end
  return nil, why == nil
end

local function agrees(text: string, reads: boolean, what: string)
  assert(#text >= LARGE, what .. " is not large: " .. tostring(#text))
  local read = false
  for i = 1, #WAYS do
    local why, ok = disagreement(text, i)
    assert(why == nil, what .. ": " .. tostring(why))
    read = read or ok
  end
  assert(read == reads, what .. (if reads then " did not read" else " read" end))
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

local function test_a_large_text_reads_as_it_does_whole()
  local rows = many(ROW, LARGE)
  local members = many('"k%d": %d, "n%d": null', LARGE)
  local some, others = many(ROW, LARGE // 2), many('"k%d": %d', LARGE // 2)
  local space = (" "):rep(PAST_A_PIECE)
  local long = '"' .. ("x\\n\\\\\\\""):rep(LARGE // 6) .. '"'
  local texts: {string: string} = {
    ["an array"] = " \t\r\n[" .. rows .. " ] \n",
    ["an object"] = "{" .. members .. "}",
    ["numbers"] = "[" .. many("%d", LARGE) .. "]",
    ["nulls"] = "[" .. many("null", LARGE // 2) .. ",1," .. many("null, 2", LARGE // 2) .. ",null]",
    ["big numbers"] = "[" .. many("123456789012345678901234567890, 1e400, -0, %d.5", LARGE) .. "]",
    ["large in large"] = '{"meta": {"n": 1}, "a\\u0062" : [ [' .. some .. "] , [], [" .. some .. "],{" .. others ..
      '} ] , "last": null}',
    ["long strings"] = "[" .. long .. ", " .. long .. ' ,{"k":' .. long .. "}, 1]",
    ["only space"] = "[" .. (" "):rep(LARGE) .. "]",
    ["a lone string"] = long,
    ["lone surrogates"] = '["\\ude00",' .. rows .. ',"\\ud83d","' .. ("x"):rep(PAST_A_PIECE) .. '\\udbff"]',
    ["a long key"] = "{" .. members .. ',"\\u0061' .. ("x"):rep(PAST_A_PIECE) .. '" : 1, "b":2}',
    ["an element whose document outgrows the memory lent to it"] = "[" .. rows .. ',{"k":[' .. ("1,"):rep(15000) .. "1]}]",
    ["a long number"] = "[" .. rows .. ",0." .. ("1"):rep(PAST_A_PIECE) .. ",1]",
    ["space around small elements"] = "[" .. rows .. "," .. space .. "1" .. space .. "," .. space .. "[" .. space ..
      "]" .. space .. ", null" .. space .. "]",
    ["space around small members"] = "{" .. members .. "," .. space .. '"a"' .. space .. ":" .. space .. "null" .. space ..
      ',"b":{"c":1}' .. space .. "}",
    ["large containers nested deep"] = ("["):rep(5) .. ('{"a":['):rep(15) .. rows ..
      ("]}"):rep(15) .. ("]"):rep(5),
  }
  for what, text in pairs(texts) do
    agrees(text, true, what)
  end
end

local function test_a_large_text_is_refused_as_it_is_whole()
  local rows = many(ROW, LARGE)
  local members = many('"k%d":%d', LARGE)
  local large = "[" .. many("%d", PAST_A_PIECE) .. "]"
  local texts: {string: string} = {
    ["no close"] = "[" .. rows,
    ["the wrong close"] = "[" .. rows .. "}",
    ["the wrong close of a small element"] = "[" .. rows .. ',{"a":1],2]',
    ["a small element and a large one, no comma"] = "[" .. rows .. ",[1] " .. large .. "]",
    ["a small element after a long space, then another"] = "{" .. members .. ',"a":' .. (" "):rep(PAST_A_PIECE) .. "[1] [2]}",
    ["the wrong close of a large element"] = "[[" .. rows .. "},1]",
    ["text after"] = "[" .. rows .. "] 1",
    ["a literal misspelled before a long space"] = "[" .. rows .. ",nul" .. (" "):rep(PAST_A_PIECE) .. "]",
    ["a long number that is none"] = "[" .. rows .. ",1" .. ("1"):rep(PAST_A_PIECE) .. "x]",
    ["a comma last"] = "[" .. rows .. ",]",
    ["a comma first"] = "[," .. rows .. "]",
    ["a comma before a large value"] = "[," .. large .. "," .. rows .. "]",
    ["a comma before a large string"] = '[,"' .. ("x"):rep(LARGE) .. '"]',
    ["two commas"] = "[" .. rows .. ",," .. rows .. "]",
    ["only commas"] = "[" .. (","):rep(LARGE) .. "]",
    ["only commas in an object"] = "{" .. (","):rep(LARGE) .. "}",
    ["two large values, no comma"] = "[" .. rows .. "," .. large .. " " .. large .. "]",
    ["a large value after a comma, then a comma last"] = "[" .. large .. "," .. rows .. "," .. large .. ",]",
    ["a member without its colon"] = "{" .. members .. ',"a" ' .. large .. "}",
    ["a member whose key is a number"] = "{" .. members .. ",1:" .. large .. "}",
    ["a member without its key"] = "{" .. members .. "," .. large .. "}",
    ["a string cut short"] = "[" .. rows .. ',"' .. ("x"):rep(PAST_A_PIECE),
    ["a control character in a long string"] = "[" .. rows .. ',"' .. ("x"):rep(PAST_A_PIECE) .. '\n"]',
    ["bytes that are not UTF-8"] = "[" .. rows .. ',"\xff"]',
    ["a backslash outside a string"] = "[" .. rows .. ',\\"a"]',
  }
  for what, text in pairs(texts) do
    agrees(text, false, what)
  end
end

--- One comma to a byte is no JSON, and gets no table with room for as many elements.
local function test_commas_alone_take_little_memory()
  local first = '"' .. ("x"):rep(PAST_A_PIECE) .. '"'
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

local function test_a_key_twice_in_a_large_object_is_found_across_its_pieces()
  local members = many('"k%d":null', LARGE)
  local large = "[" .. many("%d", PAST_A_PIECE) .. "]"
  for what, last in pairs({ ["small"] = "1", ["null"] = "null", ["large"] = large,
      ["null before a long space"] = "null" .. (" "):rep(PAST_A_PIECE) }) do
    local text = '{"a":null,' .. members .. ',"\\u0061":' .. last .. "}"
    agrees(text, true, what)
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

--- A large text drawn as containers one in another, each holding small elements and maybe a large one, with an edit now and
--- then that mostly breaks it.
local function gen_large(src: Fuzz.Source): string
  local small: {string} = { "1", "null", "-2.5e3", '""', '"a\\\\"', '"\\"]"', "[]", '{"a":[{}]}', "[1,[2],3]", " true ",
    '"\xc3\xa9\\u00e9"', "18446744073709551616", '"\\ud83d"', (" "):rep(PAST_A_PIECE) .. "null" .. (" "):rep(PAST_A_PIECE),
    "[" .. ("1,"):rep(15000) .. "1]" }
  local function run(object: boolean, bytes: integer, salt: string): string
    local parts: mut {string} = {}
    local length = 0
    -- The long string keeps the elements few, so that an input costs little.
    local some = { Fuzz.pick(src, small), Fuzz.pick(src, small), '"' .. ("pad, "):rep(50) .. '"' }
    while length < bytes do
      local value = Array.at(some, #parts % 3 + 1)
      local part = if object then '"' .. salt .. tostring(#parts) .. '":' .. value else value end
      parts[#parts + 1] = part
      length = length + #part + 1
    end
    return table.concat(parts, Fuzz.pick(src, { ",", ", ", ",\n" }))
  end
  local text = Fuzz.pick(src, { "1", '"' .. ("s\\\\"):rep(PAST_A_PIECE // 2) .. '"', "[]" })
  local levels = src:int(1, 5)
  for level = 1, levels do
    local object = src:int(0, 1) == 0
    local sizes: {integer} = { 1, 100, 16 * 1024, 33 * 1024 }
    local before = run(object, if level == levels then LARGE else Fuzz.pick(src, sizes) end, "b")
    local after = run(object, Fuzz.pick(src, sizes), if src:int(0, 7) == 0 then "b" else "c" end)
    text = before .. "," .. (if object then '"large":' else "" end) .. text .. "," .. after
    text = if object then "{" .. text .. "}" else "[" .. text .. "]" end
  end
  if src:int(0, 2) == 0 then
    local at = src:int(1, #text)
    local edit = Fuzz.pick(src, { "", ",", "]", "}", "[", "{", '"', "\\", ":", " ", "1" })
    text = text:sub(1, at - 1) .. edit .. text:sub(at + src:int(0, 1))
  end
  return text
end

local function fuzz_a_large_text_decodes_as_it_does_whole(): Fuzz.Target
  return Fuzz.target({
    name = "json large text",
    gen = gen_large,
    check = function(input: string): boolean, string
      if input:find("#", 1, true) ~= nil then return true, "" end
      local why, read = disagreement(input, #input % #WAYS + 1)
      if why ~= nil then return false, why end
      Fuzz.label(if read then "read" else "refused" end)
      return true, ""
    end,
    shares = { read = 0.4, refused = 0.05 },
  })
end
