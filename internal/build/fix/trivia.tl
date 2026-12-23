--- The comments and tokens of a lexed source as one stream in source order, with what lies between each two
--- neighbours: the first layer of the Teal formatter ([`lang.lexer`] keeps comments on the token after them, which a
--- printer cannot walk in order).
---
--- The stream is comments and tokens and ends with the `$EOF$` token, whose text is empty. Whitespace is not an item.
--- What it said is kept as the line structure alone: the line breaks before each item (`newlines`, `blank`), and for a
--- comment whether it trails code (`trailing`) or stands on a line of its own. Columns and spaces within a line are the
--- printer's to choose; the [`Lexer.Comment`] says where a comment began, for the comments that keep their column.
---
--- A line break is `\n`, `\r`, `\r\n` or `\n\r`, each one, as the lexer counts them. The stream does not say which
--- a source used: a printer writes `\n`. The bytes of a token or a comment are untouched, a long string's breaks
--- among them.
local Lexer = require("lang.lexer")

local find, sub = string.find, string.sub

local record Trivia
  --- The items of a source, as columns by the place of the item, so that a token costs no table of its own.
  record Stream
    --- The number of the token ([`Lexer.Tokens`]) that each item is, or, for a comment, the token it is kept on: the
    --- first token after it, the `$EOF$` for a comment past the last. The last item is the `$EOF$` itself.
    token: mut {integer}
    --- The comment that an item is; nil for a token. A long comment, which the grammar cuts and the lexer refuses, runs
    --- to its closing bracket.
    comment: mut {integer: Lexer.Comment}
    --- The line breaks between the end of the item before and the start of each: 0 on the line where that one ends. The
    --- first item has the breaks before it, so the `#!` line, when there is one, is line 1.
    newlines: mut {integer}
    --- Whether a line with nothing on it lies before the item: `newlines` is at least 2, or at least 1 where the item
    --- before ended with a line break of its own or there is none and no `#!` line. Nil where none does.
    blank: mut {integer: boolean}
    --- Whether a comment begins on the line where the token before it ends, or where a trailing comment before it ends.
    --- Nil for a token and for any other comment, which stands on a line of its own or follows a comment that does (its
    --- `newlines` is then 0).
    trailing: mut {integer: boolean}
    --- The `#!` line of the source without its line break, or nil. The lexer skips it, so it is no item;
    --- `newlines` of the first item counts from its line.
    shebang: string?
  end

  --- The stream of `source`, which `tokens` is the lexing of ([`Lexer.lex`]). It does not look at the lexer's
  --- errors: an unterminated long comment is one token to the end of the file, so a caller refuses a source that
  --- has errors before it uses the stream.
  of: function(source: string, tokens: Lexer.Tokens): Stream
end

local function byte(text: string, at: integer): integer?
  return string.byte(text, at)
end

--- Whether `text` ends in a line break.
local function ends_in_break(text: string): boolean
  local last = byte(text, #text)
  return last == 10 or last == 13
end

--- How many line breaks `text` holds.
local function breaks_in(text: string): integer
  local count, from = 0, 1
  while true do
    local at = find(text, "[\r\n]", from)
    if at == nil then
      return count
    end
    local c, d = byte(text, at), byte(text, at + 1)
    from = if (d == 10 or d == 13) and d ~= c then at + 2 else at + 1 end
    count = count + 1
  end
end

function Trivia.of(source: string, tokens: Lexer.Tokens): Trivia.Stream
  local token: mut {integer} = {}
  local comment_at: mut {integer: Lexer.Comment} = {}
  local newlines: mut {integer} = {}
  local blank: mut {integer: boolean} = {}
  local trailing: mut {integer: boolean} = {}
  local shebang: string? = nil
  if sub(source, 1, 2) == "#!" then
    shebang = sub(source, 1, (find(source, "[\r\n]", 3) or (#source + 1)) - 1)
  end

  local at = 0
  -- The line the item before ends on, and whether the cursor is at the start of a line there: at the start of the file
  -- (the `#!` line ends mid-line) and after a token that took its break.
  local line = 1
  local line_start = shebang == nil
  --- Adds the item of `i` that begins on line `y`, and returns its breaks.
  local function add(i: integer, y: integer): integer
    at = at + 1
    local breaks = y - line
    token[#token + 1] = i
    newlines[#newlines + 1] = breaks
    if breaks >= 2 or (breaks == 1 and line_start) then
      blank[at] = true
    end
    return breaks
  end

  for i = 1, Lexer.count(tokens) do
    local comments = tokens.comments[i]
    if comments ~= nil then
      -- Whether the item before is a token or a comment that trails one.
      local trails = at > 0
      for _, comment in ipairs(comments) do
        trails = add(i, comment.y) == 0 and trails
        comment_at[at] = comment
        if trails then
          trailing[at] = true
        end
        line, line_start = comment.y + breaks_in(comment.text), ends_in_break(comment.text)
      end
    end
    local _ = add(i, Lexer.y(tokens, i))
    local text = Lexer.text(tokens, i)
    line_start = ends_in_break(text)
    line = Lexer.yend(tokens, i) + (if line_start then 1 else 0 end)
  end
  return { token = token, comment = comment_at, newlines = newlines, blank = blank, trailing = trailing, shebang = shebang }
end

return Trivia
