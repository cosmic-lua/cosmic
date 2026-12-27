--- A declaration's source, read from its file by name.
local Doc = require("cosmic.doc")
local Fs = require("cosmic.fs")

local MONEY <const> = [[
--- Money.
local Money = {}

local record Shop
  --- A price.
  record Price
    cents: integer
  end

  type Row = {string: integer}
end

local NAMES <const>: {string} = {
  "a",

  "b",
}

local first, second = 1, 2

local type Kind =
  "cash"
  | "card"

--- Not this comment.

--- Cents as text.
--- Two lines.
function Money.format(cents: integer,
                      sign?: string):
    (string) | (nil, string)
  local function digits(n: integer): string return tostring(n) end
  if cents < 0 then
    return nil, "end"
  end
  return (sign or "") .. digits(cents)
end

function Shop.Price:close() end

return Money
]]

--- Returns the line ranges (`first-last`) where [`Doc.source`] finds `name` in `path`.
local function places(name: string, path: string): string
  local out: mut {string} = {}
  for _, at in ipairs(assert(Doc.source(name, { path }))) do
    out[#out + 1] = tostring(at.first) .. "-" .. tostring(at.last)
  end
  return table.concat(out, " ")
end

--- Each kind of declaration is found by its whole name and its last part, from its comment to its end.
local function test_a_declaration_is_given_whole(tmp: string)
  local path = tmp .. "/money.tl"
  assert(Fs.write(path, MONEY))
  local lines: {string: string} = { ["Money.format"] = "27-37", format = "27-37", ["Money.format.digits"] = "32-32",
    ["Shop.Price"] = "5-8", Shop = "4-11", Row = "10-10", NAMES = "13-17", first = "19-19", Kind = "21-23",
    ["Shop.Price:close"] = "39-39", ["Price.close"] = "39-39", Money = "1-2", cents = "", nothing = "" }
  for name, wanted in pairs(lines) do
    local got = places(name, path)
    assert(got == wanted, name .. ": " .. got .. ", not " .. wanted)
  end
  local at = assert(assert(Doc.source("format", { path }))[1])
  assert(at.path == path and at.name == "Money.format", at.name)
  assert(at.text:sub(1, 19) == "--- Cents as text.\n" and at.text:sub(-4) == "\nend", at.text)
end

--- A long string belongs to its enclosing declaration, and text inside it is not a declaration. A one-line function
--- may have a comment after its `end`.
local function test_a_long_string_neither_ends_nor_declares(tmp: string)
  local path = tmp .. "/text.tl"
  assert(Fs.write(path, "local TEXT <const> = [==[\nlocal function in_text()\nend\n]] \n]==]\n\n" ..
      "--[[ a\nlocal gone = 1\n]]\nlocal quote = \"[[ \\\" -- \" -- it's [[\nlocal function made(): string\n" ..
      "  local s = [[\nend\n]]\n  return s\n  local function last() end\nend\n\nlocal function one() end -- one\n" ..
      "local function dash(): string return \" -- \" end\nlocal schema Notes\n  a: integer\nend\n"))
  local lines: {string: string} = { TEXT = "1-5", in_text = "", gone = "", quote = "10-10", made = "11-17", ["made.last"] = "16-16",
    one = "19-19", dash = "20-20", Notes = "21-23" }
  for name, wanted in pairs(lines) do
    local got = places(name, path)
    assert(got == wanted, name .. ": " .. got .. ", not " .. wanted)
  end
end

--- A missing qualified name lists declarations with the same last part. A missing file and an invalid declaration
--- name each fail with an error.
local function test_what_is_not_found_is_told(tmp: string)
  local path = tmp .. "/money.tl"
  assert(Fs.write(path, MONEY))
  local none, why = Doc.source("Cash.format", { path })
  assert(none == nil and tostring(why) == "nothing declares Cash.format; declarations with that last name:\n" .. path ..
      ":29: Money.format", why)
  local gone, gone_why = Doc.source("format", { tmp .. "/gone.tl" })
  assert(gone == nil and tostring(gone_why):find("gone.tl", 1, true) ~= nil, gone_why)
  local bad, bad_why = Doc.source("money.", { path })
  assert(bad == nil and tostring(bad_why) == "money. is not a declaration name", bad_why)
end
