--- [`cosmic.yaml`] held to yaml-test-suite, the test cases that YAML's own maintainers keep.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Yaml = require("cosmic.yaml")

local DIRECTORY <const> = "vendor/yaml-test-suite/src"

Test.policy{ grants = { { path = "vendor/yaml-test-suite/src", letters = "r" } } }

--- The bytes the cases write as marks, so that a reader of the file sees them.
local function unmarked(text: string): string
  local out = text:gsub("\u{2423}", " "):gsub("\u{BB}", "\t"):gsub("\u{2190}", "\r"):gsub("\u{21D4}", "\u{FEFF}")
    :gsub("\u{21B5}", ""):gsub("\u{220E}\n$", "")
  -- A tab is drawn as wide as it is shown, with dashes before its mark.
  local count = 1
  while count > 0 do out, count = out:gsub("\u{2014}\t", "\t") end
  return out
end

--- The field `name` of a case; nil where it has none.
local function field(case: Json.Value, name: string): Json.Value?
  return assert(Json.object_of(case))[name]
end

--- The JSON `text` as [`Json.encode`] writes its value.
local function rewritten(text: string): string
  local value, why = Json.decode(text, { null_value = Json.null })
  assert(value ~= nil, why)
  return assert(Json.encode(value))
end

--- The valid cases that are refused on purpose, by how the refusal opens.
local REFUSED <const>: {string: string} = {
  ["anchors and aliases are not read"] = "26DV 2SXE 3GZX 3R3P 6BFJ 6KGN 7BMT 7BUB 8XYN BU8L CN3R E76Z F2C7 FTA2 JS2J PW8X SKE5 U3XV V55R " ..
    "W5VH X38W Y2GN ZH7C",
  ["directives are not read"] = "27NA 2LFX 5TYM 6CK3 6LVF BEC7 C4HZ CC74 DK95/8 MUS6/3 MUS6/4 MUS6/5 MUS6/6 MUS6/7 P76L RTP8 " ..
    "U3C3 W4TN Z9M4 ZYU8 ZYU8/2 ZYU8/3 ZYU8/4",
  ["tags are not read"] = "2AUY 2XXW 33X3 52DL 565N 57H4 6JWB 735Y 74H7 7FWL 8MK2 CUP7 EHF6 FH7J HMQ5 J7PZ LE5A M5C3 S4JQ " ..
    "UGM3 UKK6/3 WZ62 Z67P",
  ["there is no key before this colon"] = "2JQS CFD4 NHX8 S3PD SM9W/2 UKK6",
  ["a second document starts here"] = "35KP 6WLZ 6XDY 6ZKB 7Z25 9DXL 9KAX 9WXW JHB9 KSS4 L383 M7A3 NKF9 PUW8 RZT7 U9NS UT92",
  ["the key %s needs a colon, a space"] = "4ABK 8KB6 9BXH NJ66",
  ["a pair in a list needs its own braces"] = "4FJ6 87E4 8UDB 9MMW L9U5 LQZ7 QF4Y",
  ["a key marked by ? is not read"] = "5WE3 6M2F 6PBE 7W2P A2M4 CT4Q DFF7 FRK4 GH63 JTV5 KK5P L94M M2N8 M2N8/2 M5DY RR7F RZP5 S9E8 " ..
    "V9D5 X8DW XW4D ZWK4",
  ["a tab indents this line"] = "6CA3 6HB6 DK95 Q5MG",
  ["a key stands on one line"] = "9SA2",
  ["a key is text"] = "LX3P Q9WF SBG9",
}

--- The valid cases with no JSON in the suite, and what they read as: a text that holds no document reads as null.
local UNSTATED <const>: {string: string} = {
  ["2G84/4"] = '""', ["4MUZ/2"] = '{"foo":"bar"}', ["96NN/2"] = '{"foo":"\\tbar"}', ["JEF9/3"] = '["\\n"]',
  ["8G76"] = "null", ["98YD"] = "null", AVM7 = "null", HWV9 = "null", QT73 = "null",
}

--- Every case that is not valid is refused, and every valid one is read as the suite says or is in one of the tables.
local function test_each_case_is_read_as_the_suite_says_or_refused_on_purpose()
  local reasons: mut {string: string} = {}
  for reason, ids in pairs(REFUSED) do
    for id in ids:gmatch("%S+") do
      reasons[id] = reason
    end
  end
  local passed, invalid, refused = 0, 0, 0
  local failures: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(DIRECTORY))) do
    -- Each file is itself YAML, of the part that is read.
    local file = Yaml.decode(assert(Fs.read(DIRECTORY .. "/" .. name)))
    for at, case in ipairs(assert(Json.array_of(file))) do
      local id = name:gsub("%.yaml$", "") .. (if at > 1 then "/" .. tostring(at) else "" end)
      local input = unmarked(assert(Json.string_of(field(case, "yaml"))))
      local got, trouble = Yaml.decode(input)
      local why = tostring(trouble):gsub("^yaml: line %d+, column %d+: ", "")
      local reason = reasons[id]
      if field(case, "fail") == true then
        invalid = invalid + 1
        if got ~= nil then
          failures[#failures + 1] = id .. " is not valid, and reads as " .. assert(Json.encode(got))
        end
      elseif reason ~= nil then
        refused = refused + 1
        if got ~= nil or why:gsub('^the key ".-" needs', "the key %%s needs"):sub(1, #reason) ~= reason then
          failures[#failures + 1] = id .. " is not refused by \"" .. reason .. "\": " .. why
        end
      elseif got == nil then
        failures[#failures + 1] = id .. " is valid, and is refused: " .. why
      else
        passed = passed + 1
        local want = UNSTATED[id] or
          rewritten((assert(Json.string_of(field(case, "json")), id)))
        local text = assert(Json.encode(got))
        if text ~= want then
          failures[#failures + 1] = id .. " reads as " .. text .. ", not " .. want
        end
      end
    end
  end
  assert(#failures == 0, table.concat(failures, "\n"))
  assert(passed == 179 and invalid == 94 and refused == 133,
    ("%d cases read, %d not valid, %d refused on purpose"):format(passed, invalid, refused))
end
