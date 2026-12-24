--- The layout of a Teal source: the third layer of the formatter, which writes the stream of
--- [`internal.build.fix.trivia`] with the gap between neighbours on a line chosen from the roles of
--- [`internal.build.fix.roles`], the start of each line chosen from the levels of [`internal.build.fix.blocks`] and the brackets of
--- [`internal.build.fix.continuation`], and the breaks added by [`internal.build.fix.breaks`].
---
--- What this layer decides, from the role of each token and never from the whitespace the author wrote:
--- - a binary operator has one space each side, a unary operator hugs its operand (`-x`, `#t`; the operator `not`
---   keeps its space, and one before `not` hugs it: `-not a`), as the `...` of a spread does (`{ ...r, a = 1 }`);
--- - a comma has none before and one after, a `:` none before and one after, a call, an index and a field are
---   closed up;
--- - a table has its entries one space inside its braces (`{ a = 1, 2 }`) and an empty one is `{}`, and a key is
---   `["b"] = 2`, its brackets closed on it unless it begins with a long string (`[ [[x]] ]`);
--- - an attribute has one space before and none inside (`local x <const>`), and sits before the annotation;
--- - a table given to a call without parentheses is closed up to the callee (`Test.policy{ a = 1 }`).
--- A type keeps the author's own spacing, byte for byte, as do the type parameters of a declaration (`<P,Q>`) and the
--- body of a record, an interface or an enum, which authors align in columns: each of its lines begins at the column
--- it had in the source, moved as the declaration moved. (A record that holds a method is laid out as any code.)
---
--- A line that begins a statement or a member is indented two columns for each body it is in, as
--- [`internal.build.fix.blocks`] counts them, and a word that closes a body (`end`, `else`, `elseif`, `until`, the `|` of a
--- `match` arm) stands level with the construct. Any other line is a continuation, which [`internal.build.fix.continuation`]
--- indents from the brackets open where it starts. A type that spans lines keeps the author's spacing: each line
--- after the first begins at the column it began at in the source, moved as the statement that holds the type
--- moved (so a type that begins on a continuation line does not move with that line).
---
--- A comment is laid out by where it stands:
--- - one that follows code on its line stays on that line, a space after the code (the gap of the source, in the body
---   of a record, an interface or an enum);
--- - one on a line of its own and lined up with the code after it (the same column in the source) takes that code's
---   indentation;
--- - any other keeps its column, moved as the statement it is in moved, or as the code after it moved where that
---   begins a statement. Before the word that closes a body that code is the last statement of the body (the
---   statement that holds the body, where there is none, and for a function written in an expression the line it
---   begins on), so a comment inside a body does not come out on the side of the closer, and a comment in an
---   empty body does not move unless its statement did;
--- - a column is a count of bytes, a tab one of them, as the lexer counts it;
--- - its bytes are never changed, trailing whitespace included: a comment is the author's text, and the previous
---   formatter wrote it as it found it.
---
--- The line structure is the source's: a break is kept as one `\n`, a run of blank lines is one, the `#!` line and
--- every comment are kept, and the file ends with a single `\n`. No token is changed, and the only tokens added
--- or removed are the comma of a table and the `;` that ends a statement, which is deleted:
--- - a table whose `}` begins a line ends with a comma after its last entry, and one whose `}` follows its last
---   entry on the line has none (`{ 1, 2, }` is `{ 1, 2 }`);
--- - the comma is not added after an entry that ends in a function type with return types (`x as function(): A`),
---   which a `,` would read on as another return type;
---
--- A binary operator that begins a line goes to the end of the line before, ahead of any comment that line ends in,
--- and the operand after it takes the line (`a\n  and b` is `a and\n  b`). An operator is left where it is when a
--- blank line is before it, or when a comment ends its line and another lies between it and the code before it.
---
--- The line breaks of the source are all kept, and the layout adds a break in two cases, both decided by
--- [`internal.build.fix.breaks`]. A statement that follows another on its line begins a line, and a block is opened to its
--- full form (each body's first statement and each word that ends a body on a line of its own) unless it is to stay
--- on one line. A statement that moves takes its continuation lines with it, as they are indented from the line the
--- statement is on. The layout does not wrap, and removes no break. Neither break is added in a line a marker
--- holds (`-- checked: code`, [`internal.build.markers`]): the marker holds the findings of its line, and a break could leave it
--- on a line that has none, so a block written on such a line stays on it, a `for` loop too.

local Ast = require("lang.ast")
local Blocks = require("internal.build.fix.blocks")
local Breaks = require("internal.build.fix.breaks")
local Continuation = require("internal.build.fix.continuation")
local Equiv = require("internal.build.fix.equiv")
local Lexer = require("lang.lexer")
local Markers = require("internal.build.markers")
local Nodes = require("internal.build.fix.nodes")
local Parser = require("lang.parser")
local Roles = require("internal.build.fix.roles")
local Trivia = require("internal.build.fix.trivia")

local record Layout
  --- `source` laid out and "", or nil and why it is refused: the first lexical or syntax error, worded
  --- `name:line:column: message`. It does not wrap or join lines, and checks nothing of what it writes: the
  --- formatter of a file is [`internal.build.fix.format`]. A declaration file is read as `dialect` "decl" (`tl` by default).
  of: function(source: string, name: string, dialect?: Ast.Dialect): string?, string
end

--- The roles after which the next token is closed up to it.
local TIGHT_AFTER <const>: {string: boolean} = {
  call_open = true, group_open = true, unary = true, index_open = true, key_open = true, dot = true,
  method_colon = true, attr_open = true, angle_open = true, empty_open = true,
}

--- The roles before which the token is closed up to the one before.
local TIGHT_BEFORE <const>: {string: boolean} = {
  comma = true, colon = true, question = true, dot = true, method_colon = true, call_open = true,
  paren_close = true, index_open = true, wide_open = true, index_close = true, key_close = true, attr_close = true,
  angle_open = true, angle_close = true, empty_close = true,
}

--- Two characters that, written together, are one token instead of the two: closing up the gap between tokens
--- that end and begin so would change the source.
local JOINS <const>: {string: boolean} = {
  ["--"] = true, [".."] = true, ["=="] = true, ["<="] = true, [">="] = true, ["~="] = true, ["<<"] = true,
  [">>"] = true, ["//"] = true, ["::"] = true, ["[["] = true, ["[="] = true,
}

--- Whether tokens `left` and `right` written with nothing between would lex as something else.
local function joins(left: string, right: string): boolean
  local a, b = left:sub(-1), right:sub(1, 1)
  if a:find("^[%w_]$") ~= nil and b:find("^[%w_]$") ~= nil then
    return true
  end
  return JOINS[a .. b] == true
end

--- The comments and tokens to be written, in that order, as columns by place ([`Trivia.Stream`]) with the breaks before
--- each as this layer places them. A pass with nothing to change returns what it was given, down to the columns of the
--- stream, so a pass writes only to columns it made ([`no_items`]).
local record Placed
  token: mut {integer}
  comment: mut {integer: Lexer.Comment}
  newlines: mut {integer}
  blank: mut {integer: boolean}
  --- The column of the source an item's line is measured from, where that is not its own ([`from_of`]): for the operand
  --- that takes the line of an operator that moved, that operator's; for the token or comment that takes the line of a
  --- deleted `;` ([`without_semicolons`]), that `;`'s.
  from: mut {integer: integer}
  --- Whether an item is the comma this layer adds to a table, which is no token of the source: `token` is then the one it
  --- follows.
  comma: mut {integer: boolean}
end

--- No items, for a pass that writes them in another order, or not all of them.
local function no_items(): Placed
  return { token = {}, comment = {}, newlines = {}, blank = {}, from = {}, comma = {} }
end

--- Adds item `i` of `placed` to `out`, with `newlines` before it, `blank` for whether a blank line is, and its line
--- measured from the column `from` of the source, nil for its own. Returns its place in `out`.
local function add(out: Placed, placed: Placed, i: integer, newlines: integer, blank: boolean, from: integer?): integer
  local at = #out.token + 1
  out.token[#out.token + 1] = placed.token[i]!
  out.newlines[#out.newlines + 1] = newlines
  local comment = placed.comment[i]
  if comment ~= nil then out.comment[at] = comment end
  if blank then out.blank[at] = true end
  if from ~= nil then out.from[at] = from end
  if placed.comma[i] == true then out.comma[at] = true end
  return at
end

--- Adds item `i` of `placed` to `out` as it is, and returns its place there.
local function append(out: Placed, placed: Placed, i: integer): integer
  return add(out, placed, i, placed.newlines[i]!, placed.blank[i] == true, placed.from[i])
end

--- The bytes that item `i` of `placed` writes.
local function text_of(placed: Placed, tokens: Lexer.Tokens, i: integer): string
  local comment = placed.comment[i]
  if comment ~= nil then return comment.text end
  return if placed.comma[i] == true then "," else Lexer.text(tokens, placed.token[i]!) end
end

--- The offset in the source of the first byte of item `i` of `placed`, which is not a comma this layer adds.
local function offset_of(placed: Placed, tokens: Lexer.Tokens, i: integer): integer
  local comment = placed.comment[i]
  return if comment ~= nil then comment.offset else Lexer.offset(tokens, placed.token[i]!) end
end

--- The column of the source that the line of item `i` of `placed` is measured from.
local function from_of(placed: Placed, tokens: Lexer.Tokens, i: integer): integer
  local from = placed.from[i]
  if from ~= nil then return from end
  local comment = placed.comment[i]
  return if comment ~= nil then comment.x else Lexer.x(tokens, placed.token[i]!) end
end

--- Whether item `i` of `placed` is a token of the source that is `text`.
local function spells(placed: Placed, tokens: Lexer.Tokens, i: integer, text: string): boolean
  local t = placed.token[i]
  return t ~= nil and placed.comment[i] == nil and placed.comma[i] ~= true and Lexer.text(tokens, t) == text
end

--- Where the line being written has reached.
local record Writer
  --- The bytes written on it.
  mut col: integer
end

--- The role of what item `i` of `placed` writes.
local function role_of(placed: Placed, i: integer, roled: Roles.Roled): Roles.Role
  return if placed.comma[i] == true then "comma" else Roles.role(roled, placed.token[i]!) end
end

--- The gap between items `i - 1` and `i` of `placed`, which follow each other on a line.
local function gap(source: string, placed: Placed, tokens: Lexer.Tokens, i: integer, roled: Roles.Roled,
                   plan: Continuation.Plan): string
  if placed.comma[i - 1] ~= true and placed.comma[i] ~= true then
    local a, b = placed.token[i - 1]!, placed.token[i]!
    local region = Roles.region(roled, b)
    -- The author's spacing inside a type and inside the type parameters of a declaration; a table given to a call
    -- without parentheses is closed up to the callee.
    if (region ~= 0 and region == Roles.region(roled, a)) or (plan.bare[a] == true and plan.bare[b] == true) then
      return source:sub(offset_of(placed, tokens, i - 1) + #text_of(placed, tokens, i - 1), offset_of(placed, tokens, i) - 1)
    end
    if plan.sugar[b] == true then
      return ""
    end
  end
  local tight = TIGHT_AFTER[role_of(placed, i - 1, roled)] == true or TIGHT_BEFORE[role_of(placed, i, roled)] == true
  if tight and not joins(text_of(placed, tokens, i - 1), text_of(placed, tokens, i)) then
    return ""
  end
  return " "
end

--- Whether item `i` of `placed` is a binary operator that begins a line with no blank line before it.
local function leads(placed: Placed, i: integer, plan: Continuation.Plan): boolean
  return placed.newlines[i]! > 0 and placed.comment[i] == nil and plan.operators[placed.token[i]!] == true and
    placed.blank[i] ~= true
end

--- The items of `stream` in the order they are written: a binary operator that begins a line follows the code
--- before it, ahead of the comments between, and the operand after it begins its line. The operator is left where
--- it is when a blank line is before it, or when a comment ends its line and another lies between it and the code.
local function with_operators(stream: Trivia.Stream, tokens: Lexer.Tokens, plan: Continuation.Plan): Placed
  local placed: Placed = {
    token = stream.token, comment = stream.comment, newlines = stream.newlines, blank = stream.blank, from = {}, comma = {},
  }
  local any = false
  for i = 1, #placed.token do
    if leads(placed, i, plan) then
      any = true
      break
    end
  end
  if not any then return placed end
  local out = no_items()
  local count = #placed.token
  -- Where the operator stood that the next token is the operand of, 0 where none moved.
  local owed_x = 0
  local i = 1
  while i <= count do
    if placed.comment[i] ~= nil then
      local _ = append(out, placed, i)
      i = i + 1
      continue
    end
    if owed_x > 0 and placed.newlines[i] == 0 then
      local _ = add(out, placed, i, 1, false, owed_x)
    else
      local _ = append(out, placed, i)
    end
    owed_x = 0
    -- The next token. One that is an operator to move follows this one, ahead of the comments between, unless a comment
    -- lies there and another ends the operator's line: that one would then follow a comment of a line of its own.
    local after = i + 1
    while placed.comment[after] ~= nil do
      after = after + 1
    end
    if after <= count and leads(placed, after, plan) and not (stream.trailing[after + 1] == true and after > i + 1) then
      local _ = add(out, placed, after, 0, false, nil)
      for between = i + 1, after - 1 do
        local _ = append(out, placed, between)
      end
      owed_x = Lexer.x(tokens, placed.token[after]!)
      i = after + 1
    else
      i = i + 1
    end
  end
  return out
end

--- `placed` with the comma of each table settled: one whose `}` begins a line ends with a comma, and one that
--- does not has none.
local function with_commas(placed: Placed, tokens: Lexer.Tokens, plan: Continuation.Plan): Placed
  if #plan.tables == 0 then return placed end
  -- The place of each token: the tokens are in their order, each in one place.
  local at: mut {integer} = {}
  for i = 1, #placed.token do
    if placed.comment[i] == nil then
      at[#at + 1] = i
    end
  end
  local wanted: mut {integer: boolean} = {}
  local drop: mut {integer: boolean} = {}
  for _, list in ipairs(plan.tables) do
    local close = at[list.close]
    if close ~= nil then
      local p = close - 1
      while p >= 1 and placed.comment[p] ~= nil do
        p = p - 1
      end
      if p >= 1 then
        local own_line = placed.newlines[close]! > 0
        if spells(placed, tokens, p, ",") then
          -- A comma that begins its own line is left, as is one a comment parts from the brace.
          if not own_line and placed.newlines[p] == 0 then
            drop[p] = true
          end
        elseif placed.token[p] == list.last and own_line and plan.swallows[list.last] ~= true then
          wanted[p] = true
        end
      end
    end
  end
  if next(wanted) == nil and next(drop) == nil then return placed end
  local out = no_items()
  for i = 1, #placed.token do
    if drop[i] ~= true then
      local _ = append(out, placed, i)
    end
    if wanted[i] == true then
      out.token[#out.token + 1] = placed.token[i]!
      out.newlines[#out.newlines + 1] = 0
      out.comma[#out.token] = true
    end
  end
  return out
end

--- `placed` without the `;` that end statements but those `kept` names (by place), and the places in the result where a
--- `;` that began its line was deleted: the item after the run, or after the comment that took its line.
local function semicolons_dropped(placed: Placed, tokens: Lexer.Tokens,
                                  kept: {integer: boolean}): Placed, {integer: integer}
  local out = no_items()
  -- The place of the `;` that began the run, 0 for none, and whether any `;` of the run has a blank line before it.
  local owed = 0
  local owed_blank = false
  -- Each seam, by its place in `out`, to the place in `placed` of the `;` that began the run.
  local seams: mut {integer: integer} = {}
  -- Where a comment took the line of such a `;`, that `;`'s place: the next item on a line of its own is the seam.
  local parting = 0
  for i = 1, #placed.token do
    local newlines = placed.newlines[i]!
    if kept[i] ~= true and spells(placed, tokens, i, ";") then
      -- A `;` that is the file's first item begins its line too.
      if (newlines > 0 or #out.token == 0) and owed == 0 then
        owed, owed_blank = i, placed.blank[i] == true
      elseif owed ~= 0 and placed.blank[i] == true then
        -- A blank line before a later `;` of the run is the author's too: the run keeps one if any of it has one.
        owed_blank = true
      end
    else
      if parting > 0 and newlines > 0 then
        seams[#out.token + 1] = parting
        parting = 0
      end
      if owed == 0 then
        local _ = append(out, placed, i)
      elseif newlines == 0 then
        local at = add(out, placed, i, placed.newlines[owed]!, owed_blank, from_of(placed, tokens, owed))
        if placed.comment[i] ~= nil then parting = owed else seams[at] = owed end
      else
        -- The run ends its line: the item after it has a break of its own, and keeps the run's blank line.
        local at = add(out, placed, i, newlines, owed_blank or placed.blank[i] == true, placed.from[i])
        seams[at] = owed
      end
      owed = 0
    end
  end
  return out, seams
end

--- The `;`, by place, that stand between a value and a `(`: without one Lua reads a call of the value, and the parser
--- refuses the `(` that begins a line there (`call_on_new_line`). Of a run of them, the last.
local function before_parentheses(placed: Placed, tokens: Lexer.Tokens): mut {integer: boolean}
  local kept: mut {integer: boolean} = {}
  local value = false
  local semicolon = 0
  for i, t in ipairs(placed.token) do
    if placed.comment[i] == nil then
      if spells(placed, tokens, i, ";") then
        semicolon = i
      else
        if semicolon > 0 and value and spells(placed, tokens, i, "(") then
          kept[semicolon] = true
        end
        semicolon = 0
        value = tokens.kind[t] == "identifier" or spells(placed, tokens, i, ")") or spells(placed, tokens, i, "]") or
          spells(placed, tokens, i, "}") or spells(placed, tokens, i, "!")
      end
    end
  end
  return kept
end

--- `placed` without the `;` that end statements, which the parser reads as no statement (a file it lays out parses, so a
--- `;` it holds ends one), but those before a `(` ([`before_parentheses`]). The line break before one moves to what follows it on its line, and a statement that followed
--- one on its line begins a line ([`internal.build.fix.breaks`]), so no two statements become one.
---
--- A `;` that begins its line parts the comments before its line's end from a declaration after it: a doc comment is
--- the run of comments on the lines just after the code before it ([`internal.build.fix.equiv`]), and the `;` is code.
--- Where such comments would join the doc comment of the declaration once it is gone, the `;` and the rest of its run
--- stay. `documented` gives the tokens that begin a declaration, asked only where a `;` parts comments.
local function without_semicolons(placed: Placed, tokens: Lexer.Tokens, documented: function(): {integer: boolean}): Placed
  local any = false
  for _, kind in ipairs(tokens.kind) do
    if kind == ";" then
      any = true
      break
    end
  end
  if not any then return placed end
  local kept = before_parentheses(placed, tokens)
  local out, seams = semicolons_dropped(placed, tokens, kept)
  local keeps = false
  local starts: {integer: boolean}? = nil
  for at, semicolon in pairs(seams) do
    -- Only a comment on a line of its own can be part of a doc comment: one at the end of a line of code is none.
    if at > 1 and out.comment[at - 1] ~= nil and (out.newlines[at - 1]! > 0 or at == 2) and out.blank[at] ~= true then
      -- The comments after the seam join the run before it, up to the token they lead to, unless a blank line comes first.
      local later = at
      while true do
        local t = out.token[later]
        if t == nil or (later > at and out.blank[later] == true) then break end
        if out.comment[later] == nil then
          starts = starts or documented()
          if assert(starts)[t] == true then
            -- The run is kept from its last `;` that begins a line, the one that parts the comments.
            local from, i = semicolon, semicolon + 1
            while spells(placed, tokens, i, ";") do
              if placed.newlines[i]! > 0 then from = i end
              i = i + 1
            end
            for k = from, i - 1 do
              kept[k] = true
            end
            keeps = true
          end
          break
        end
        later = later + 1
      end
    end
  end
  if not keeps then return out end
  local again, _ = semicolons_dropped(placed, tokens, kept)
  return again
end

--- The text of `placed`, the items of `source` in the order they are written, laid out by `roled` and `cursor`,
--- whose `plan` and levels are those of the tree that `source` parses to, whose tokens are `tokens`.
local function laid_out(source: string, placed: Placed, shebang: string?, tokens: Lexer.Tokens, roled: Roles.Roled,
                        cursor: Continuation.Cursor, breaks: Breaks.Plan, held: {integer: boolean}): string
  local out: mut {string} = {}
  local line: Writer = { col = 0 }
  local function put(text: string)
    out[#out + 1] = text
    local last = text:find("\n[^\n]*$")
    line.col = if last == nil then line.col + #text else #text - last end
  end
  if shebang ~= nil then
    put(shebang .. "\n")
  end

  --- Whether `comment`, kept on the token `on` and measured from the column `from` of the source, begins where that
  --- token does.
  local function lines_up(comment: Lexer.Comment, on: integer, from: integer): boolean
    local x = Lexer.x(tokens, on)
    -- The end of the file has no code to line up with: its column is where the last line ended.
    return (from == x or comment.x == x) and Lexer.kind(tokens, on) ~= "$EOF$"
  end

  --- The leftmost column that a line of each region has in the source, by the region's first token: the lines that
  --- begin with a token of it that continues it ([`Roles.continues`]), and those of its comments that line up with no
  --- token after them.
  local leftmost: mut {integer: integer} = {}
  local previous = 0
  -- The last item is the end of the file, which is not written.
  local count = #placed.token - 1
  for i = 1, count do
    local on = placed.token[i]!
    local comment = placed.comment[i]
    if placed.newlines[i]! > 0 then
      local t = on
      local col = Lexer.x(tokens, t) - 1
      local from = from_of(placed, tokens, i)
      if comment ~= nil and not lines_up(comment, on, from) then
        t = cursor.levels.anchors[t] or t
        col = from - 1
      end
      local region = if t > 0 then Roles.region(roled, t) else 0 end
      if region ~= 0 and Roles.continues(roled, t, previous) then
        leftmost[region] = math.min(leftmost[region] or col, col)
      end
    end
    if comment == nil then previous = on end
  end
  --- How far the lines of the region of token `t` move: as the statement that holds them, or less far left where that
  --- would put one of them left of column 0, so that they all keep their offsets from one another.
  local function region_shift(t: integer): integer
    return math.max(cursor.shift, -(leftmost[Roles.region(roled, t)] or 0))
  end

  --- The column a line that begins with token `t` takes: that of the continuation or the structure, or for a token
  --- of a type that began on an earlier line, the column it had in the source moved as the statement that holds
  --- the type moved.
  local function token_column(t: integer, prev_token: integer): integer
    if Roles.continues(roled, t, prev_token) then
      return Lexer.x(tokens, t) - 1 + region_shift(t)
    end
    if Lexer.text(tokens, t) == ";" then
      -- A `;` that begins its line stays only where it parts comments from a declaration ([`without_semicolons`]): it
      -- lines up with what follows it.
      local lined = t
      while Lexer.text(tokens, lined) == ";" do
        lined = lined + 1
      end
      return Continuation.column(cursor, lined)
    end
    return Continuation.column(cursor, t)
  end

  --- The column of `comment` where it begins a line. It is kept on the token `at`, and is measured from the column `from`
  --- of the source ([`from_of`]).
  local function comment_column(comment: Lexer.Comment, at: integer, from: integer, prev_token: integer): integer
    local x = Lexer.x(tokens, at)
    if lines_up(comment, at, from) then
      -- A `;` is deleted ([`without_semicolons`]), so the comment lines up with the token after it.
      local lined = at
      while Lexer.text(tokens, lined) == ";" do
        lined = lined + 1
      end
      return token_column(lined, prev_token)
    end
    local levels = cursor.levels
    local anchor = levels.anchors[at]
    local shift = cursor.shift
    if anchor ~= nil then
      -- A function written in an expression is laid out from its line, any other body from its statement.
      shift = if anchor == 0 then 0 elseif cursor.plan.literal_opens[anchor] == true then
        Continuation.row_shift(cursor, anchor) else cursor.shifts[anchor] or 0 end
    elseif levels.starts[at] == true then
      shift = token_column(at, prev_token) - (x - 1)
    elseif Roles.continues(roled, at, prev_token) then
      -- Inside a type that goes on over several lines, it is one of those lines.
      shift = region_shift(at)
    end
    return math.max(0, from - 1 + shift)
  end

  -- The tokens a break is due before whether or not the source has one: the statements that share a line, and the
  -- pieces of each block once it is opened.
  -- A line a marker holds is not broken: the marker holds a finding on that line, and which of its pieces has the
  -- finding is the checker's to know, so a break could leave the marker on a line without it.
  local forced: mut {integer: boolean} = {}
  for t, _ in pairs(breaks.parted) do
    if held[Lexer.y(tokens, t)] ~= true then
      forced[t] = true
    end
  end
  --- Whether opening `block` would break a line a marker holds: a piece that shares such a line. The block then stays as
  --- the source has it, whole, so that it is never half opened.
  local function breaks_held(block: Breaks.Construct): boolean
    for _, piece in ipairs(block.pieces) do
      local y = Lexer.y(tokens, piece)
      if held[y] == true and piece > 1 and Lexer.yend(tokens, piece - 1) == y then
        return true
      end
    end
    return false
  end

  --- The column the code from item `from` to the token `last` ends at, written on one line after what is written.
  local function flat_end(from: integer, last: integer): integer
    local col = line.col
    for k = math.max(from, 2), count do
      local t = placed.token[k]!
      -- A comma that is added comes after its token.
      if t > last or (t == last and placed.comma[k] == true) then break end
      col = col + #gap(source, placed, tokens, k, roled, cursor.plan) + #text_of(placed, tokens, k)
    end
    return col
  end

  local prev_token = 0
  for index = 1, count do
    local t = placed.token[index]!
    local comment = placed.comment[index]
    local is_token = comment == nil and placed.comma[index] ~= true
    local newlines = placed.newlines[index]!
    local one_break = newlines > 0
    if is_token then
      local block = breaks.constructs[t]
      if block ~= nil and block.shares and not breaks_held(block) then
        local end_col = if block.bounded and block.inline and block.flat then flat_end(index, block.last) else 0 end
        if Breaks.opens(block, end_col) then
          for _, piece in ipairs(block.pieces) do
            forced[piece] = true
          end
        end
      end
      one_break = one_break or forced[t] == true
    end
    local starts_line = index == 1 or one_break
    local blank = placed.blank[index] == true
    if index == 1 then
      if shebang ~= nil and blank then
        put("\n")
      end
    elseif one_break then
      put(if blank then "\n\n" else "\n" end)
    elseif placed.comment[index - 1] ~= nil then
      -- Not reached for a source that lexed: a comment runs to its line's end.
      put("\n")
    elseif comment ~= nil then
      -- Authors align the comments that end the lines of a body they have aligned.
      local on = placed.token[index - 1]!
      if placed.comma[index - 1] == true or not Roles.in_body(roled, on) then
        put(" ")
      else
        put(source:sub(Lexer.stop(tokens, on), comment.offset - 1))
      end
    else
      put(gap(source, placed, tokens, index, roled, cursor.plan))
    end
    if starts_line then
      local column = if comment ~= nil then comment_column(comment, t, from_of(placed, tokens, index), prev_token) else
        token_column(t, prev_token) end
      put((" "):rep(column))
    end
    local at = line.col
    local text = text_of(placed, tokens, index)
    put(text)
    if is_token then
      -- A token that took a line the source did not give it moves as the line it left moved: it began no line there,
      -- so the column it was at says nothing of how what is measured from it is laid out.
      local from = if one_break and newlines == 0 then at - cursor.row + 1 else from_of(placed, tokens, index) end
      -- The members of a kept body begin no statement that moves the lines after them.
      if Roles.in_body(roled, t) then
        from = at - region_shift(t) + 1
      end
      Continuation.wrote(cursor, t, at, from, text, starts_line)
      prev_token = t
    end
  end
  if count > 0 then
    put("\n")
  end
  return table.concat(out)
end

function Layout.of(source: string, name: string, dialect?: Ast.Dialect): string?, string
  local lexed = Lexer.lex(source, name)
  local parsed = Parser.parse(lexed, name, dialect or "tl")
  local first = parsed.errors[1]
  if first ~= nil then
    return nil, string.format("%s:%d:%d: %s", name, first.y, first.x, first.msg)
  end
  local stream = Trivia.of(source, lexed.tokens)
  local listed = Nodes.of(parsed.chunk)
  local roled = Roles.of(listed)
  local levels = Blocks.of(listed)
  local plan = Continuation.of(listed)
  local with_code = with_commas(with_operators(stream, lexed.tokens, plan), lexed.tokens, plan)
  local placed = without_semicolons(with_code, lexed.tokens, function(): {integer: boolean}
    return Equiv.documented(listed)
  end)
  local breaks = Breaks.of(listed)
  local held: mut {integer: boolean} = {}
  for _, mark in ipairs(Markers.read(source, name, lexed.tokens).marks) do
    held[mark.line] = true
  end
  return laid_out(source, placed, stream.shebang, lexed.tokens, roled, Continuation.start(plan, levels), breaks, held), ""
end

return Layout
