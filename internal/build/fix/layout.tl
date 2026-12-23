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

--- One comment or token to be written, with the breaks before it as this layer places them.
local record Placed
  item: Trivia.Item
  mut newlines: integer
  mut blank: boolean
  --- The column of the source its line is measured from: its own, or for the operand that takes the line of an
  --- operator that moved, that operator's, where the operand takes its place; for the token or comment that takes the
  --- line of a deleted `;` ([`without_semicolons`]), that `;`'s.
  mut from: integer
  --- Whether it is the comma this layer adds to a table, which is no token of the source.
  comma: boolean
end

--- Where the line being written has reached.
local record Writer
  --- The bytes written on it.
  mut col: integer
end

--- The role of what `placed` writes.
local function role_of(placed: Placed, roled: Roles.Roled): Roles.Role
  return if placed.comma then "comma" else Roles.role(roled, placed.item.token) end
end

--- The gap between `before` and `placed`, which follow each other on a line.
local function gap(source: string, before: Placed, placed: Placed, roled: Roles.Roled,
                   plan: Continuation.Plan): string
  local a, b = before.item, placed.item
  if not before.comma and not placed.comma then
    local region = Roles.region(roled, b.token)
    if region ~= 0 and region == Roles.region(roled, a.token) then
      return source:sub(a.offset + #a.text, b.offset - 1)
    end
  end
  if not before.comma and not placed.comma then
    -- The author's spacing inside the type parameters of a declaration; a table given to a call without
    -- parentheses is closed up to the callee.
    if plan.bare[a.token] == true and plan.bare[b.token] == true then
      return source:sub(a.offset + #a.text, b.offset - 1)
    end
    if plan.sugar[b.token] == true then
      return ""
    end
  end
  local tight = TIGHT_AFTER[role_of(before, roled)] == true or TIGHT_BEFORE[role_of(placed, roled)] == true
  if tight and not joins(a.text, b.text) then
    return ""
  end
  return " "
end

--- The items of `stream` in the order they are written: a binary operator that begins a line follows the code
--- before it, ahead of the comments between, and the operand after it begins its line. The operator is left where
--- it is when a blank line is before it, or when a comment ends its line and another lies between it and the code.
local function with_operators(stream: Trivia.Stream, plan: Continuation.Plan): {Placed}
  local items = stream.items
  local out: mut {Placed} = {}
  -- Whether the operand of an operator that moved is yet to be written, and where the operator stood.
  local owed = false
  local owed_x = 0
  for i, item in ipairs(items) do
    local placed: Placed = { item = item, newlines = item.newlines, blank = item.blank, from = item.x, comma = false }
    local moved = false
    if item.kind == "token" and plan.operators[item.token] == true and item.newlines > 0 and not item.blank then
      -- The code the operator follows, and whether a comment lies between it and the operator and one ends the
      -- operator's line: the operator's comment would then follow a comment of a line of its own.
      local at = #out
      while at >= 1 and (out[at] or placed).item.kind == "comment" do
        at = at - 1
      end
      local code = out[at]
      local after = items[i + 1]
      if code ~= nil and code.item.kind == "token" then
        local ends_operator = after ~= nil and after.kind == "comment" and after.trailing
        if not (ends_operator and #out > at) then
          placed.newlines = 0
          table.insert(out, at + 1, placed)
          moved = true
          owed = true
          owed_x = item.x
        end
      end
    elseif owed and item.kind == "token" then
      owed = false
      if placed.newlines == 0 then
        placed.newlines = 1
        placed.blank = false
        placed.from = owed_x
      end
    end
    if not moved then
      out[#out + 1] = placed
    end
  end
  return out
end

--- `placed` with the comma of each table settled: one whose `}` begins a line ends with a comma, and one that
--- does not has none.
local function with_commas(placed: {Placed}, plan: Continuation.Plan): {Placed}
  local at: mut {integer: integer} = {}
  for i, one in ipairs(placed) do
    if one.item.kind == "token" then
      at[one.item.token] = i
    end
  end
  local add: mut {integer: boolean} = {}
  local drop: mut {integer: boolean} = {}
  for _, list in ipairs(plan.tables) do
    local close = at[list.close]
    local closing = if close == nil then nil else placed[close] end
    if close ~= nil and closing ~= nil then
      local p = close - 1
      while p >= 1 and (placed[p] or closing).item.kind == "comment" do
        p = p - 1
      end
      local prev = placed[p]
      if prev ~= nil and prev.item.kind == "token" then
        local own_line = closing.newlines > 0
        if prev.item.text == "," then
          -- A comma that begins its own line is left, as is one a comment parts from the brace.
          if not own_line and prev.newlines == 0 then
            drop[p] = true
          end
        elseif prev.item.token == list.last and own_line and plan.swallows[list.last] ~= true then
          add[p] = true
        end
      end
    end
  end
  local out: mut {Placed} = {}
  for i, one in ipairs(placed) do
    if drop[i] ~= true then
      out[#out + 1] = one
    end
    if add[i] == true then
      local item = one.item
      out[#out + 1] = {
        item = {
          kind = "token", token = item.token, text = ",", offset = item.offset + #item.text, y = item.yend,
          x = item.x + #item.text, yend = item.yend, newlines = 0, blank = false, trailing = false,
        },
        newlines = 0, blank = false, from = item.x + #item.text, comma = true,
      }
    end
  end
  return out
end

--- `placed` without the `;` that end statements but those `kept` names (by place), and the places in the result where a
--- `;` that began its line was deleted: the item after the run, or after the comment that took its line.
local function semicolons_dropped(placed: {Placed}, kept: {integer: boolean}): {Placed}, {integer: integer}
  local out: mut {Placed} = {}
  local owed: Placed? = nil
  local owed_at = 0
  -- Whether any `;` of the run has a blank line before it.
  local owed_blank = false
  -- Each seam, by its place in `out`, to the place in `placed` of the `;` that began the run.
  local seams: mut {integer: integer} = {}
  -- Where a comment took the line of such a `;`, that `;`'s place: the next item on a line of its own is the seam.
  local parting = 0
  for i, one in ipairs(placed) do
    if one.item.kind == "token" and one.item.text == ";" and kept[i] ~= true then
      -- A `;` that is the file's first item begins its line too.
      if (one.newlines > 0 or #out == 0) and owed == nil then
        owed, owed_at, owed_blank = one, i, one.blank
      elseif owed ~= nil and one.blank then
        -- A blank line before a later `;` of the run is the author's too: the run keeps one if any of it has one.
        owed_blank = true
      end
    else
      if parting > 0 and one.newlines > 0 then
        seams[#out + 1] = parting
        parting = 0
      end
      -- The item is copied where it changes: `placed` is laid out again if a run is kept.
      if owed ~= nil and one.newlines == 0 then
        one = { item = one.item, newlines = owed.newlines, blank = owed_blank, from = owed.from, comma = one.comma }
        if one.item.kind == "comment" then parting = owed_at else seams[#out + 1] = owed_at end
      elseif owed ~= nil then
        if owed_blank then
          -- The run ends its line: the item after it has a break of its own, and keeps the run's blank line.
          one = { item = one.item, newlines = one.newlines, blank = true, from = one.from, comma = one.comma }
        end
        seams[#out + 1] = owed_at
      end
      owed = nil
      out[#out + 1] = one
    end
  end
  return out, seams
end

--- `placed` without the `;` that end statements, which the parser reads as no statement (a file it lays out parses, so a
--- `;` it holds ends one). The line break before one moves to what follows it on its line, and a statement that followed
--- one on its line begins a line ([`internal.build.fix.breaks`]), so no two statements become one.
---
--- A `;` that begins its line parts the comments before its line's end from a declaration after it: a doc comment is
--- the run of comments on the lines just after the code before it ([`internal.build.fix.equiv`]), and the `;` is code.
--- Where such comments would join the doc comment of the declaration once it is gone, the `;` and the rest of its run
--- stay. `documented` gives the tokens that begin a declaration, asked only where a `;` parts comments.
local function without_semicolons(placed: {Placed}, documented: function(): {integer: boolean}): {Placed}
  local none: {integer: boolean} = {}
  local out, seams = semicolons_dropped(placed, none)
  local kept: mut {integer: boolean} = {}
  local keeps = false
  local starts: {integer: boolean}? = nil
  for at, semicolon in pairs(seams) do
    local before, seam = out[at - 1], out[at]
    -- Only a comment on a line of its own can be part of a doc comment: one at the end of a line of code is none.
    if before ~= nil and seam ~= nil and before.item.kind == "comment" and (before.newlines > 0 or at == 2) and
        not seam.blank then
      -- The comments after the seam join the run before it, up to the token they lead to, unless a blank line comes first.
      local later = at
      while true do
        local item = out[later]
        if item == nil or (later > at and item.blank) then break end
        if item.item.kind ~= "comment" then
          starts = starts or documented()
          if assert(starts)[item.item.token] == true then
            -- The run is kept from its last `;` that begins a line, the one that parts the comments.
            local from, i = semicolon, semicolon + 1
            while placed[i] ~= nil and assert(placed[i]).item.kind == "token" and assert(placed[i]).item.text == ";" do
              if assert(placed[i]).newlines > 0 then from = i end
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
  local again, _ = semicolons_dropped(placed, kept)
  return again
end

--- The text of `placed`, the items of `source` in the order they are written, laid out by `roled` and `cursor`,
--- whose `plan` and levels are those of the tree that `source` parses to, whose tokens are `tokens`.
local function laid_out(source: string, placed: {Placed}, shebang: string?, tokens: Lexer.Tokens, roled: Roles.Roled,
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

  --- Whether the comment `item`, measured from the column `from` of the source, begins where the token after it does.
  local function lines_up(item: Trivia.Item, from: integer): boolean
    local x = Lexer.x(tokens, item.token)
    -- The end of the file has no code to line up with: its column is where the last line ended.
    return (from == x or item.x == x) and Lexer.kind(tokens, item.token) ~= "$EOF$"
  end

  --- The leftmost column that a line of each region has in the source, by the region's first token: the lines that
  --- begin with a token of it that continues it ([`Roles.continues`]), and those of its comments that line up with no
  --- token after them.
  local leftmost: mut {integer: integer} = {}
  local previous = 0
  for _, one in ipairs(placed) do
    if one.newlines > 0 and not one.comma and one.item.kind ~= "eof" then
      local t = one.item.token
      local col = Lexer.x(tokens, t) - 1
      if one.item.kind == "comment" and not lines_up(one.item, one.from) then
        t = cursor.levels.anchors[t] or t
        col = one.from - 1
      end
      local region = if t > 0 then Roles.region(roled, t) else 0 end
      if region ~= 0 and Roles.continues(roled, t, previous) then
        leftmost[region] = math.min(leftmost[region] or col, col)
      end
    end
    if one.item.kind == "token" and not one.comma then previous = one.item.token end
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

  --- The column a comment on a line of its own begins at, measured from the column `from` of the source: its own, or
  --- for a comment that took the line of a deleted `;` ([`without_semicolons`]), that `;`'s.
  local function comment_column(item: Trivia.Item, from: integer, prev_token: integer): integer
    local at = item.token
    local x = Lexer.x(tokens, at)
    if lines_up(item, from) then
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
  local at_index: mut {integer: integer} = {}
  for i, one in ipairs(placed) do
    if one.item.kind == "token" and not one.comma then
      at_index[one.item.token] = i
    end
  end

  --- The column the code from `placed[from]` to `placed[to]` ends at, written on one line after what is written.
  local function flat_end(from: integer, to: integer): integer
    local col = line.col
    for k = from, to do
      local one = placed[k]
      local before = placed[k - 1]
      if one ~= nil and before ~= nil then
        col = col + #gap(source, before, one, roled, cursor.plan) + #one.item.text
      end
    end
    return col
  end

  local before: Placed? = nil
  local prev_token = 0
  for index, one in ipairs(placed) do
    local item = one.item
    if item.kind == "eof" then
      break
    end
    local one_break = one.newlines > 0
    if item.kind == "token" and not one.comma then
      local block = breaks.constructs[item.token]
      if block ~= nil and block.shares and not breaks_held(block) then
        local last = at_index[block.last]
        local end_col = if block.bounded and block.inline and block.flat and last ~= nil then
          flat_end(index, last) else 0 end
        if Breaks.opens(block, end_col) then
          for _, piece in ipairs(block.pieces) do
            forced[piece] = true
          end
        end
      end
      one_break = one_break or forced[item.token] == true
    end
    local starts_line = before == nil or one_break
    if before == nil then
      if shebang ~= nil and one.blank then
        put("\n")
      end
    elseif one_break then
      put(if one.blank then "\n\n" else "\n" end)
    elseif before.item.kind == "comment" then
      -- Not reached for a source that lexed: a comment runs to its line's end.
      put("\n")
    elseif item.kind == "comment" then
      -- Authors align the comments that end the lines of a body they have aligned.
      if before.comma or before.item.kind ~= "token" or not Roles.in_body(roled, before.item.token) then
        put(" ")
      else
        put(source:sub(before.item.offset + #before.item.text, item.offset - 1))
      end
    else
      put(gap(source, before, one, roled, cursor.plan))
    end
    if starts_line then
      local column = if item.kind == "comment" then comment_column(item, one.from, prev_token) else
        token_column(item.token, prev_token) end
      put((" "):rep(column))
    end
    local at = line.col
    put(item.text)
    if item.kind == "token" and not one.comma then
      -- A token that took a line the source did not give it moves as the line it left moved: it began no line there,
      -- so the column it was at says nothing of how what is measured from it is laid out.
      local from = if one_break and one.newlines == 0 then at - cursor.row + 1 else one.from end
      -- The members of a kept body begin no statement that moves the lines after them.
      if Roles.in_body(roled, item.token) then
        from = at - region_shift(item.token) + 1
      end
      Continuation.wrote(cursor, item.token, at, from, item.text, starts_line)
      prev_token = item.token
    end
    before = one
  end
  if before ~= nil then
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
  local placed = without_semicolons(with_commas(with_operators(stream, plan), plan), function(): {integer: boolean}
    return Equiv.documented(parsed.chunk)
  end)
  local breaks = Breaks.of(listed)
  local held: mut {integer: boolean} = {}
  for _, mark in ipairs(Markers.read(source, name, lexed.tokens).marks) do
    held[mark.line] = true
  end
  return laid_out(source, placed, stream.shebang, lexed.tokens, roled, Continuation.start(plan, levels), breaks, held), ""
end

return Layout
