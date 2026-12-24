--- The `require` that a file lacks is put under those it has, or before its first statement and that statement's comment.

local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local RequireFix = require("internal.build.require_fix")
local Test = require("cosmic.test")

Test.policy{}

local function chunk_of(text: string): Parser.Parsed
  return Parser.parse(Lexer.lex(text, "t.tl"), "t.tl", "tl")
end

local LINE <const> = "local X = require(\"m.x\")"

local function test_where_the_line_goes()
  local cases: {{string}} = {
    { "print(1)\n", LINE .. "\n\nprint(1)\n" },
    { "--- What it is.\n\nprint(1)\n", "--- What it is.\n\n" .. LINE .. "\n\nprint(1)\n" },
    { "-- one\n  -- two\nprint(1)\n", LINE .. "\n\n-- one\n  -- two\nprint(1)\n" },
    { "\n-- its own\nprint(1)\n", "\n" .. LINE .. "\n\n-- its own\nprint(1)\n" },
    { "local A = require(\"a\")\nlocal type B = require('b') -- why\n\nprint(1)",
      "local A = require(\"a\")\nlocal type B = require('b') -- why\n" .. LINE .. "\n\nprint(1)" },
    { "local A = require(\"a\")", "local A = require(\"a\")\n" .. LINE },
    { "local a = require(\"a\").b\nprint(a)", LINE .. "\n\nlocal a = require(\"a\").b\nprint(a)" },
    { "--- The first statement's, or the file's.\nprint(1)\n" },
    { "#!/usr/bin/env cosmic\n--- The file's.\nprint(1)\n" },
    { "-- Whose it is.\n--- The file's.\nprint(1)\n" },
    { "#!/usr/bin/env cosmic\n-- one\nprint(1)\n", "#!/usr/bin/env cosmic\n" .. LINE .. "\n\n-- one\nprint(1)\n" },
    { "local A = require(\"a\") --[[ why\n more ]]\nprint(A)" },
    { "print(1) --[[ a\n-- b\n]]\n", LINE .. "\n\nprint(1) --[[ a\n-- b\n]]\n" },
    { "--[[\na\n-- b ]]\nprint(1)\n" },
    -- another statement on the line, or none at all
    { "local A = require(\"a\") print(A)" },
    { "-- nothing\n" },
  }
  for _, case in ipairs(cases) do
    local text, want = case[1]!, case[2]
    local rewrite = RequireFix.rewrite(chunk_of(text).chunk, text, "X", "m.x")
    if rewrite == nil then
      assert(want == nil, text)
    else
      local place = rewrite.place!
      local made = text:sub(1, place.offset - 1) .. (rewrite.text or "") .. text:sub(place.offset + place.length)
      assert(made == want, made)
      local _, breaks = text:sub(1, place.offset - 1):gsub("\n", "")
      assert(place.y == breaks + 1, text .. ": line " .. tostring(place.y))
    end
  end
end

local function test_the_name_a_module_is_held_under()
  local text = "local A = require(\"m.a\")\nlocal type B = require(\"m.b\")\nprint(A)\nlocal C = require(\"m.c\")\n"
  local chunk = chunk_of(text).chunk
  local ends = #text
  assert(RequireFix.name_of(chunk, "m.a", ends, false) == "A")
  assert(RequireFix.name_of(chunk, "m.b", ends, true) == "B" and RequireFix.name_of(chunk, "m.b", ends, false) == nil)
  assert(RequireFix.name_of(chunk, "m.c", ends, false) == "C")
  assert(RequireFix.name_of(chunk, "m.c", text:find("print", 1, true) or 0, false) == nil, "it is required below")
  assert(RequireFix.name_of(chunk, "m.d", ends, true) == nil)
end
