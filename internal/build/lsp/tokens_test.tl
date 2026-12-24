--- Holds [`internal.build.lsp.tokens`]: the numbers of the tokens, over lines and in each encoding.

local Test = require("cosmic.test")
local tokens = require("internal.build.lsp.tokens")

Test.policy{}

--- Holds the tokens of `text` to `want`, each `line:character+length type`, with places from 0.
local function check(text: string, encoding: string, want: string)
  local data = tokens.of(text, encoding).data
  local got: mut {string} = {}
  local line, character = 0, 0
  for i = 1, #data, 5 do
    local down, along = assert(data[i]), assert(data[i + 1])
    line = line + down
    character = if down == 0 then character + along else along end
    got[#got + 1] = ("%d:%d+%d %s"):format(line, character, assert(data[i + 2]), assert(tokens.legend.tokenTypes[assert(data[i + 3]) + 1]))
  end
  local said = table.concat(got, ", ")
  assert(said == want, "got " .. said)
end

local function test_tokens_are_placed_from_the_one_before()
  check("return nil\r\n\r\nreturn 1", "utf-16", "0:0+6 keyword, 0:7+3 enumMember, 2:0+6 keyword, 2:7+1 number")
  check("", "utf-16", "")
end

local function test_a_string_of_several_lines_is_a_token_on_each()
  check("x = [[a\n\nbc]] -- d", "utf-16", "0:2+1 operator, 0:4+3 string, 2:0+4 string, 2:5+4 comment")
end

local function test_characters_are_of_the_encoding()
  check("f('é😀', 1)", "utf-16", "0:0+1 function, 0:2+5 string, 0:9+1 number")
  check("f('é😀', 1)", "utf-8", "0:0+1 function, 0:2+8 string, 0:12+1 number")
end
