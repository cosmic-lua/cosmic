--- The items of a [`internal.build.fix.trivia`] stream one by one, for the tests of the formatter. Test support.
local Lexer = require("lang.lexer")
local Trivia = require("internal.build.fix.trivia")

local record trivia_fixture
  enum Kind
    "token"
    "comment"
    "eof"
  end

  --- One item: its stream columns and the lexer's data for the token or comment.
  record Item
    kind: Kind
    token: integer
    text: string
    offset: integer
    y: integer
    x: integer
    --- The line the item ends on: the line of its last byte, or the next line if the text ends in a line break.
    --- Computed here: the stream shows it only in the `newlines` of the next item.
    yend: integer
    newlines: integer
    blank: boolean
    trailing: boolean
  end

  --- A stream with its items one by one, ending with the end of the file.
  record Stream
    items: {Item}
    shebang: string?
  end

  --- Returns the stream [`Trivia.of`] builds from `source` and `tokens`.
  of: function(source: string, tokens: Lexer.Tokens): Stream

  --- Returns `text` with each line break recognized by the lexer (`\n`, `\r`, `\r\n` or `\n\r`) replaced by `\n`.
  normal_breaks: function(text: string): string
end

function trivia_fixture.normal_breaks(text: string): string
  local out: mut {string} = {}
  local from = 1
  while true do
    local found = text:find("[\r\n]", from)
    if found == nil then
      out[#out + 1] = text:sub(from)
      return table.concat(out)
    end
    out[#out + 1] = text:sub(from, found - 1) .. "\n"
    local c, d = text:byte(found), text:byte(found + 1)
    from = if (d == 10 or d == 13) and d ~= c then found + 2 else found + 1 end
  end
end

--- Returns the number of line breaks in `text`.
local function breaks_in(text: string): integer
  local _, count = trivia_fixture.normal_breaks(text):gsub("\n", "")
  return count
end

function trivia_fixture.of(source: string, tokens: Lexer.Tokens): trivia_fixture.Stream
  local stream = Trivia.of(source, tokens)
  local out: mut {trivia_fixture.Item} = {}
  for i, t in ipairs(stream.token) do
    local comment = stream.comment[i]
    local text = if comment ~= nil then comment.text else Lexer.text(tokens, t) end
    local y = if comment ~= nil then comment.y else Lexer.y(tokens, t) end
    local yend = if comment ~= nil then y + breaks_in(text) else
      Lexer.yend(tokens, t) + (if text:find("[\r\n]$") ~= nil then 1 else 0 end) end
    out[#out + 1] = {
      kind = if comment ~= nil then "comment" elseif Lexer.kind(tokens, t) == "$EOF$" then "eof" else "token" end,
      token = t, text = text, offset = if comment ~= nil then comment.offset else Lexer.offset(tokens, t) end,
      y = y, x = if comment ~= nil then comment.x else Lexer.x(tokens, t) end, yend = yend,
      newlines = stream.newlines[i]!, blank = stream.blank[i] == true, trailing = stream.trailing[i] == true,
    }
  end
  return { items = out, shebang = stream.shebang }
end

return trivia_fixture
