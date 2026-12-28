--- Lays out a Teal source file. This is the third layer of the formatter. It writes the token stream from
--- [`internal.build.fix.trivia`], choosing horizontal spacing from [`internal.build.fix.roles`], line indentation
--- from [`internal.build.fix.blocks`] and [`internal.build.fix.continuation`], and line breaks from
--- [`internal.build.fix.breaks`].
---
--- Spacing rules decided from token roles, never from the author's whitespace:
--- - A binary operator has one space on each side. A unary operator has no space after it (`-x`, `#t`), except `not`,
---   which keeps a space; a unary operator before `not` has no space (`-not a`). A spread `...` also has no space
---   after it (`{ ...r, a = 1 }`).
--- - A comma or `:` has no space before and one space after. Calls, index expressions, and field accesses have no
---   space before them.
--- - A table has one space inside its braces (`{ a = 1, 2 }`), and an empty table is `{}`. A bracketed key has no
---   spaces inside its brackets (`["b"] = 2`), unless it begins with a long string (`[ [[x]] ]`).
--- - An attribute has one space before it, no spaces inside (`local x <const>`), and precedes any type annotation.
--- - A table passed to a call without parentheses has no space before it (`Test.policy{ a = 1 }`).
---
--- Types, declaration type parameters (`<P,Q>`), and the bodies of records, interfaces, and enums keep the author's
--- spacing byte for byte so column alignment is preserved. Each line of such a body starts at its original source
--- column, shifted by how much the declaration moved. A record that contains a method is laid out like ordinary code.
---
--- A line that begins a statement or member is indented two columns for each enclosing body counted by
--- [`internal.build.fix.blocks`]. A keyword that closes a body (`end`, `else`, `elseif`, `until`) aligns with the
--- opening construct. Any other line is a continuation line, indented by [`internal.build.fix.continuation`] from the
--- brackets open at its start. A multi-line type keeps the author's spacing: each line after the first starts at its
--- original source column, shifted by how much the enclosing statement moved, so a type that starts on a continuation
--- line does not shift with that line.
---
--- Comments are laid out by their position:
--- - A trailing comment stays on its line, one space after the code (or at its original gap inside a record,
---   interface, or enum body).
--- - A standalone comment aligned with the code after it (same column in the source) takes that code's indentation.
--- - Any other comment keeps its column, shifted by how much its enclosing statement moved, or by how much the
---   following code moved if that code begins a statement. Before a body-closing keyword, that reference is the last
---   statement in the body (or the statement holding the body if the body is empty, or the starting line for a
---   function expression). This keeps comments inside a body from aligning with the closer, and keeps comments in an
---   empty body fixed unless its statement moved.
--- - A column is a byte count where a tab counts as one byte, matching the lexer.
--- - Comment bytes are never changed, including trailing whitespace, because comments are the author's text.
---
--- The layout keeps the source's line structure: each line break is one `\n`, a run of blank lines becomes one blank
--- line, the `#!` line and every comment are kept, and the file ends with a single `\n`. No token is changed. The
--- only tokens added or removed are the `;` that ends a statement (which is deleted) and a table's trailing comma:
--- - a table whose `}` begins a line ends with a comma after its last entry; a table whose `}` follows its last entry
---   on the same line has no trailing comma (`{ 1, 2, }` becomes `{ 1, 2 }`).
--- - no comma is added after an entry that ends in a function type with return types (`x as function(): A`), because
---   a `,` would be parsed as another return type.
---
--- A binary operator that begins a line moves to the end of the previous line, ahead of any trailing comment on that
--- line. The operand after the operator takes its line (`a\n  and b` becomes `a and\n  b`). An operator stays where
--- it is when a blank line precedes it, or when a comment ends its line and another comment lies between it and the
--- code before it.
---
--- All source line breaks are kept, and the layout adds a break in two cases, both decided by
--- [`internal.build.fix.breaks`]. A statement that follows another on the same line starts a new line. A block is
--- expanded to its full form (each body's first statement and each word that ends a body on a line of its own) unless
--- it stays on one line. A statement that moves takes its continuation lines with it, because they are indented from
--- the line the statement is on. The layout does not wrap lines and removes no breaks. Neither break is added on a
--- line that has a marker (`-- checked: code`, [`lang.markers`]). The marker holds the findings of its line, and a
--- break could leave it on a line with no findings, so any block written on that line stays on it, including a `for`
--- loop.

local Ast = require("lang.ast")
local Blocks = require("internal.build.fix.blocks")
local Breaks = require("internal.build.fix.breaks")
local Continuation = require("internal.build.fix.continuation")
local Equiv = require("internal.build.fix.equiv")
local Lexer = require("lang.lexer")
local Markers = require("lang.markers")
local Nodes = require("internal.build.fix.nodes")
local Parser = require("lang.parser")
local Roles = require("internal.build.fix.roles")
local Trivia = require("internal.build.fix.trivia")

local record Layout
  --- Returns `source` laid out and "", or nil and the first lexical or syntax error, worded
  --- `name:line:column: message`. It does not wrap or join lines, and checks nothing of what it writes;
  --- [`internal.build.fix.format`] formats a file. A declaration file uses `dialect` "decl" (`tl` by default).
  of: function(source: string, name: string, dialect?: Ast.Dialect): string?, string
end

--- Token roles that have no space after them.
local TIGHT_AFTER <const>: {string: boolean} = {
  call_open = true, group_open = true, unary = true, index_open = true, key_open = true, dot = true,
  method_colon = true, attr_open = true, angle_open = true, empty_open = true,
}

--- Token roles that have no space before them.
local TIGHT_BEFORE <const>: {string: boolean} = {
  comma = true, colon = true, question = true, dot = true, method_colon = true, call_open = true,
  paren_close = true, index_open = true, wide_open = true, index_close = true, key_close = true, attr_close = true,
  angle_open = true, angle_close = true, empty_close = true,
}

--- Two-character sequences that lex as a single token: closing the gap between tokens that end and begin with them
--- would change the source.
local JOINS <const>: {string: boolean} = {
  ["--"] = true, [".."] = true, ["=="] = true, ["<="] = true, [">="] = true, ["~="] = true, ["<<"] = true,
  [">>"] = true, ["//"] = true, ["::"] = true, ["[["] = true, ["[="] = true,
}

--- Returns true if writing `left` and `right` with no space between them would lex differently.
local function joins(left: string, right: string): boolean
  local a, b = left:sub(-1), right:sub(1, 1)
  if a:find("^[%w_]$") ~= nil and b:find("^[%w_]$") ~= nil then
    return true
  end
  return JOINS[a .. b] == true
end

--- Comments and tokens to be written, in order, as columns by place ([`Trivia.Stream`]) with the line breaks before
--- each item as this layer places them. A pass with nothing to change returns its input unchanged, including its
--- columns, so a pass writes only to columns it created ([`no_items`]).
local record Placed
  token: mut {integer}
  comment: mut {integer: Lexer.Comment}
  newlines: mut {integer}
  blank: mut {integer: boolean}
  --- The source column an item's line is measured from when it differs from the item's own ([`from_of`]): the moved
  --- operator's column for the operand that takes its line, or the deleted `;`'s column for the token or comment that
  --- takes its line ([`without_semicolons`]).
  from: mut {integer: integer}
  --- True if an item is a trailing comma added to a table by this layer (not a source token). In that case, `token`
  --- holds the token the comma follows.
  comma: mut {integer: boolean}
end

--- Returns an empty [`Placed`] for a pass that reorders or drops items.
local function no_items(): Placed
  return { token = {}, comment = {}, newlines = {}, blank = {}, from = {}, comma = {} }
end

--- Adds item `i` of `placed` to `out` with `newlines` breaks before it, `blank` indicating a preceding blank line,
--- and source column `from` for measuring its line (nil uses the item's own column). Returns its place in `out`.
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

--- Adds item `i` of `placed` to `out` unchanged and returns its place in `out`.
local function append(out: Placed, placed: Placed, i: integer): integer
  return add(out, placed, i, placed.newlines[i]!, placed.blank[i] == true, placed.from[i])
end

--- Returns the bytes that item `i` of `placed` writes.
local function text_of(placed: Placed, tokens: Lexer.Tokens, i: integer): string
  local comment = placed.comment[i]
  if comment ~= nil then return comment.text end
  return if placed.comma[i] == true then "," else Lexer.text(tokens, placed.token[i]!) end
end

--- Returns the source byte offset of the first byte of item `i` of `placed` (not an added comma).
local function offset_of(placed: Placed, tokens: Lexer.Tokens, i: integer): integer
  local comment = placed.comment[i]
  return if comment ~= nil then comment.offset else Lexer.offset(tokens, placed.token[i]!) end
end

--- Returns the source column that the line of item `i` of `placed` is measured from.
local function from_of(placed: Placed, tokens: Lexer.Tokens, i: integer): integer
  local from = placed.from[i]
  if from ~= nil then return from end
  local comment = placed.comment[i]
  return if comment ~= nil then comment.x else Lexer.x(tokens, placed.token[i]!) end
end

--- Returns true if item `i` of `placed` is a source token whose text equals `text`.
local function spells(placed: Placed, tokens: Lexer.Tokens, i: integer, text: string): boolean
  local t = placed.token[i]
  return t ~= nil and placed.comment[i] == nil and placed.comma[i] ~= true and Lexer.text(tokens, t) == text
end

--- Current position on the line being written.
local record Writer
  --- Number of bytes written on the current line.
  mut col: integer
end

--- Returns the role of item `i` of `placed`.
local function role_of(placed: Placed, i: integer, roled: Roles.Roled): Roles.Role
  return if placed.comma[i] == true then "comma" else Roles.role(roled, placed.token[i]!) end
end

--- Returns the spacing between adjacent items `i - 1` and `i` of `placed` on the same line.
local function gap(source: string, placed: Placed, tokens: Lexer.Tokens, i: integer, roled: Roles.Roled,
                   plan: Continuation.Plan): string
  if placed.comma[i - 1] ~= true and placed.comma[i] ~= true then
    local a, b = placed.token[i - 1]!, placed.token[i]!
    local region = Roles.region(roled, b)
    -- Keep the author's spacing inside a type and inside a declaration's type parameters. Omit the space before a
    -- table passed to a call without parentheses.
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

--- Returns true if item `i` of `placed` is a binary operator that begins a line with no blank line before it.
local function leads(placed: Placed, i: integer, plan: Continuation.Plan): boolean
  return placed.newlines[i]! > 0 and placed.comment[i] == nil and plan.operators[placed.token[i]!] == true and
    placed.blank[i] ~= true
end

--- Returns the items of `stream` in output order. A binary operator that begins a line moves after the preceding
--- code, ahead of any intervening comments, and the operand after it begins its line. An operator stays where it is
--- when preceded by a blank line, or when a comment ends its line and another comment lies between it and the
--- preceding code.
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
  -- Source column of the moved operator for the upcoming operand, or 0 if no operator moved.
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
    -- Find the next token. If it is a movable operator, place it after the current token ahead of any intervening
    -- comments, unless there is both an intervening comment and a trailing comment on the operator's line (which
    -- would then follow a standalone comment).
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

--- Returns `placed` with each table's trailing comma updated: a table whose `}` begins a line ends with a comma, and
--- a table whose `}` does not has no trailing comma.
local function with_commas(placed: Placed, tokens: Lexer.Tokens, plan: Continuation.Plan): Placed
  if #plan.tables == 0 then return placed end
  -- Place in `placed` of each token, in token order.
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
          -- Leave a comma that begins its own line or is separated from the closing brace by a comment.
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

--- Returns `placed` without statement-ending `;` tokens (except those at places in `kept`), and a map of each seam
--- place in the result where a line-starting `;` was deleted (the item after the run, or after the comment that took
--- its line) to the place of the `;` that began the run.
local function semicolons_dropped(placed: Placed, tokens: Lexer.Tokens,
                                  kept: {integer: boolean}): Placed, {integer: integer}
  local out = no_items()
  -- Place of the `;` that began the current run (0 if none), and whether any `;` in the run has a preceding blank
  -- line.
  local owed = 0
  local owed_blank = false
  -- Each seam, by its place in `out`, to the place in `placed` of the `;` that began the run.
  local seams: mut {integer: integer} = {}
  -- When a comment took the line of a deleted `;`, holds that `;`'s place so the next item on its own line becomes
  -- the seam.
  local parting = 0
  for i = 1, #placed.token do
    local newlines = placed.newlines[i]!
    if kept[i] ~= true and spells(placed, tokens, i, ";") then
      -- A `;` that is the file's first item begins its line too.
      if (newlines > 0 or #out.token == 0) and owed == 0 then
        owed, owed_blank = i, placed.blank[i] == true
      elseif owed ~= 0 and placed.blank[i] == true then
        -- A blank line before a later `;` in the run is also the author's, so keep a blank line if any `;` in the run
        -- has one.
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

--- Returns the places of `;` tokens whose next token is a `(`, comments aside (so the last `;` in a run). Without
--- the `;`, Lua may parse the `(` as a call on the preceding value, which the parser refuses (`call_on_new_line`).
local function before_parentheses(placed: Placed, tokens: Lexer.Tokens): mut {integer: boolean}
  local kept: mut {integer: boolean} = {}
  local semicolon = 0
  for i = 1, #placed.token do
    if placed.comment[i] == nil then
      if semicolon > 0 and spells(placed, tokens, i, "(") then kept[semicolon] = true end
      semicolon = if spells(placed, tokens, i, ";") then i else 0 end
    end
  end
  return kept
end

--- Returns `placed` without statement-ending `;` tokens, except those before a `(` ([`before_parentheses`]). The
--- parser makes no statement of a `;` (the file parses, so every `;` in it ends a statement). The line break
--- before a deleted `;` moves to whatever follows it on its line, and a statement that followed a `;` on the same
--- line begins a new line ([`internal.build.fix.breaks`]), so no two statements merge.
---
--- A `;` that begins its line separates the comments before the end of its line from a declaration after it: a doc
--- comment is the run of comments on the lines just after the preceding code ([`internal.build.fix.equiv`]), and the
--- `;` counts as code. If removing the `;` would merge those comments into the declaration's doc comment, the `;` and
--- the rest of its run are kept. `documented` returns the tokens that begin a declaration and is called only when a
--- `;` separates comments.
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
    -- Only a comment on its own line can be part of a doc comment; a trailing comment on a code line cannot.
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

--- Returns the formatted text of `placed` (the items of `source` in output order), laid out using `roled` and
--- `cursor`. The `plan` and levels of `cursor` come from the syntax tree parsed from `source` and `tokens`.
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

  --- Returns true if `comment` (attached to token `on` and measured from source column `from`) starts at the same
  --- column as `on`.
  local function lines_up(comment: Lexer.Comment, on: integer, from: integer): boolean
    local x = Lexer.x(tokens, on)
    -- The end of the file has no code to line up with: its column is where the last line ended.
    return (from == x or comment.x == x) and Lexer.kind(tokens, on) ~= "$EOF$"
  end

  --- Leftmost source column of each region, keyed by the region's first token. Includes lines that start with a
  --- continuing token of the region ([`Roles.continues`]) and region comments that do not line up with a following
  --- token.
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
  --- Returns how far the lines of the region of token `t` move. They shift with the statement that holds them, or
  --- less far left if that would put a line left of column 0, so all lines keep their offsets from one another.
  local function region_shift(t: integer): integer
    return math.max(cursor.shift, -(leftmost[Roles.region(roled, t)] or 0))
  end

  --- Returns the column for a line that begins with token `t`. For a token in a type that began on an earlier line,
  --- this is its source column shifted with the statement that holds the type. Otherwise, it is the continuation or
  --- structure column.
  local function token_column(t: integer, prev_token: integer): integer
    if Roles.continues(roled, t, prev_token) then
      return Lexer.x(tokens, t) - 1 + region_shift(t)
    end
    if Lexer.text(tokens, t) == ";" then
      -- A `;` that begins its line stays only if it separates comments from a declaration ([`without_semicolons`]).
      -- It lines up with what follows it.
      local lined = t
      while Lexer.text(tokens, lined) == ";" do
        lined = lined + 1
      end
      return Continuation.column(cursor, lined)
    end
    return Continuation.column(cursor, t)
  end

  --- Returns the column for `comment` when it begins a line. It is kept on token `at` and measured from source column
  --- `from` ([`from_of`]).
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
      -- A function written in an expression is laid out from its line. Any other body is laid out from its statement.
      shift = if anchor == 0 then 0 elseif cursor.plan.literal_opens[anchor] == true then
        Continuation.row_shift(cursor, anchor) else cursor.shifts[anchor] or 0 end
    elseif levels.starts[at] == true then
      shift = token_column(at, prev_token) - (x - 1)
    elseif Roles.continues(roled, at, prev_token) then
      -- Inside a type that spans several lines, it is one of those lines.
      shift = region_shift(at)
    end
    return math.max(0, from - 1 + shift)
  end

  -- Tokens that require a break whether or not the source has one: statements that share a line, and the pieces of
  -- each block once it is opened. A line held by a marker is not broken. The marker holds a finding on that line, and
  -- only the checker knows which piece has the finding, so a break could leave the marker on a line without the
  -- finding.
  local forced: mut {integer: boolean} = {}
  for t, _ in pairs(breaks.parted) do
    if held[Lexer.y(tokens, t)] ~= true then
      forced[t] = true
    end
  end
  --- Returns true if opening `block` would break a line held by a marker, meaning a piece shares that line. The block
  --- then stays whole as written so it is never half opened.
  local function breaks_held(block: Breaks.Construct): boolean
    for _, piece in ipairs(block.pieces) do
      local y = Lexer.y(tokens, piece)
      if held[y] == true and piece > 1 and Lexer.yend(tokens, piece - 1) == y then
        return true
      end
    end
    return false
  end

  --- Returns the ending column if the code from item `from` to token `last` is written on one line after the current
  --- output.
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
        local end_col = if block.inline and block.flat then flat_end(index, block.last) else 0 end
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
      -- A token placed on a new line that was not in the source shifts with the line it left. It did not begin a line
      -- in the source, so its original column says nothing about the layout of anything measured from it.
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
