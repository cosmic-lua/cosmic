--- Merges the comments and tokens of a lexed source into one stream in source order, with the line structure between
--- neighbours. This is the first layer of the Teal formatter. It is needed because [`lang.lexer`] attaches comments
--- to the token after them, which a printer cannot walk in order.
---
--- The stream holds comments and tokens and ends with the `$EOF$` token, whose text is empty. Whitespace is not an
--- item. It is recorded only as line structure: the line breaks before each item (`newlines`, `blank`), and for a
--- comment, whether it trails code (`trailing`) or stands on its own line. The printer chooses columns and spaces
--- within a line. [`Lexer.Comment`] records where a comment began, for comments that keep their column.
---
--- A line break is `\n`, `\r`, `\r\n` or `\n\r`, each counted as one break as the lexer counts them. The stream does
--- not record which sequence the source used, and a printer writes `\n`. The bytes of a token or comment are
--- untouched, including line breaks inside a long string.
local Lexer = require("lang.lexer")

local find, sub = string.find, string.sub

local record Trivia
  --- The items of a source, stored as parallel arrays indexed by item position so a token needs no table of its own.
  record Stream
    --- The [`Lexer.Tokens`] index of each token item, or for a comment, the token it is attached to (the first token
    --- after it, or `$EOF$` for a comment after the last token). The last item is `$EOF$` itself.
    token: mut {integer}
    --- The comment for a comment item, or nil for a token. A long comment, which the grammar cuts and the lexer
    --- refuses, runs to its closing bracket.
    comment: mut {integer: Lexer.Comment}
    --- The number of line breaks between the end of the previous item and the start of this item, or 0 if this item
    --- starts on the same line where the previous item ends. For the first item, this counts the breaks before it, so
    --- a `#!` line (when present) is line 1.
    newlines: mut {integer}
    --- True if a blank line precedes the item: `newlines` is at least 2, or at least 1 if the previous item ended
    --- with its own line break or if there is no previous item and no `#!` line. Nil if no blank line precedes the
    --- item.
    blank: mut {integer: boolean}
    --- True for a comment that begins on the line where the preceding token or trailing comment ends. Nil for a token
    --- and for any other comment, which stands on its own line or follows a comment that does (its `newlines` is then
    --- 0).
    trailing: mut {integer: boolean}
    --- The `#!` line of the source without its line break, or nil. The lexer skips it, so it is not an item.
    --- `newlines` of the first item counts from its line.
    shebang: string?
  end

  --- Returns the stream for `source` from its `tokens` ([`Lexer.lex`]). Does not inspect the lexer's errors: an
  --- unterminated long comment is one token to the end of the file, so a caller refuses a source with errors before
  --- using the stream.
  of: function(source: string, tokens: Lexer.Tokens): Stream
end

local function byte(text: string, at: integer): integer?
  return string.byte(text, at)
end

--- Returns true if `text` ends in a line break.
local function ends_in_break(text: string): boolean
  local last = byte(text, #text)
  return last == 10 or last == 13
end

--- Returns the number of line breaks in `text`.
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
  -- The line the previous item ends on, and whether the cursor is at the start of that line: true at the start of the
  -- file (the `#!` line ends mid-line) and after a token that took its line break.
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
      -- True if the previous item is a token or a comment that trails a token.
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
