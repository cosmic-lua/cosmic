--- [`cosmic.json`] against JSONTestSuite, the texts that Nicolas Seriot collected to compare JSON readers. The first letter
--- of a file's name says what RFC 8259 asks of a reader: `y` must be read, `n` must be refused, and `i` is the reader's
--- choice, which [`CHOICES`] holds.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

local DIRECTORY <const> = "vendor/json-tests/test_parsing"

Test.policy{ grants = { { path = "vendor/json-tests/test_parsing", letters = "r" } } }

--- The texts the RFC leaves to the reader that are read: a number too small for a double is zero, and an integer past 64
--- bits is the nearest double. The others are refused: a number past a double's range, a text that is not UTF-8 or has a
--- byte order mark, a lone surrogate, and 500 arrays in one another.
local CHOICES <const>: {string: boolean} = {
  i_number_double_huge_neg_exp = true, i_number_real_underflow = true, i_number_too_big_neg_int = true,
  i_number_too_big_pos_int = true, i_number_very_big_negative_int = true,
}

--- The texts the RFC allows that are refused all the same: an object that holds a key twice, which `duplicate_keys` reads.
local TWICE <const>: {string: boolean} = {
  y_object_duplicated_key = true, y_object_duplicated_key_and_value = true,
}

--- Whether `text` is read. [`Json.check`] and [`Json.format`] must say the same, and what `format` writes must be the same
--- value.
local function is_read(name: string, text: string, opts: Json.DecodeOptions): boolean
  local value, why = Json.decode(text, opts)
  local checked, _ = Json.check(text, opts)
  local again, _ = Json.format(text, { duplicate_keys = opts.duplicate_keys })
  assert((checked ~= nil) == (value ~= nil), name .. ": check and decode disagree")
  assert((again ~= nil) == (value ~= nil), name .. ": format and decode disagree")
  if value == nil then
    assert(tostring(why):find("^json: "), name .. ": the refusal says why")
    return false
  end
  local same, _ = Json.decode(again!, opts)
  assert(same ~= nil, name .. ": what format writes is JSON")
  assert(Json.encode(same) == Json.encode(value), name .. ": format writes another value")
  return true
end

local function test_every_text_is_read_or_refused_as_the_rfc_says()
  local cases = 0
  local wrong: mut {string} = {}
  for _, file in ipairs(assert(Fs.list(DIRECTORY))) do
    local text = assert(Fs.read(DIRECTORY .. "/" .. file))
    local name = file:sub(1, -6)
    local kind = name:sub(1, 1)
    local want = kind == "y"
    if kind == "i" then want = CHOICES[name] == true end
    local got = is_read(name, text, { null_value = Json.null, duplicate_keys = TWICE[name] })
    if got ~= want then
      wrong[#wrong + 1] = name .. (if got then " is read" else " is refused" end)
    end
    if TWICE[name] == true then
      assert(not is_read(name, text, { null_value = Json.null }), name .. ": a key twice is refused")
    end
    cases = cases + 1
  end
  assert(#wrong == 0, table.concat(wrong, "\n"))
  assert(cases > 300, "the texts are there: " .. tostring(cases))
end
