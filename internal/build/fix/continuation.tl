--- Computes the starting column for lines that do not begin a statement. This is the fourth layer of the Teal
--- formatter, between [`internal.build.fix.blocks`] (lines that begin a body item or end a body) and
--- [`internal.build.fix.layout`] (which writes them).
---
--- A line that continues a statement is indented from the brackets open where it starts:
--- - A line inside a bracket begins two columns past the line that opened the bracket, or four columns in a block
---   header (the condition of an `if`, `elseif`, `while` or `until`, the head of a `for`, and the signature of a
---   function). A line that continues an entry rather than beginning the next goes two columns further.
--- - A bracket that holds one expression rather than a list of entries (a parenthesized expression, an index or a
---   key) gives its lines a single indentation.
--- - A closing bracket that begins a line stands level with the line that opened its bracket.
--- - A parameter list whose first parameter follows its `(` aligns the remaining parameters under the first.
--- - An `if` expression is a bracket from its `if` to its `end`. When `then`, `elseif`, `else`, `end`, or an arm's
---   condition or value begins a line, it is a continuation line two columns in from the `if` line and level with the
---   others. A line that continues a condition or value goes two columns further.
--- - Outside any bracket, a line continues its statement two columns in from the statement, or four in a header.
--- - The body of a function written in an expression is indented from the line the `function` is written on, and its
---   `end` returns to that line's indentation, so a function opens wherever its line sits.
--- - A bracket opened in the statement around a function belongs to that statement. The lines of the function's own
---   statements are laid out from the brackets they open.
---
--- The roles of [`internal.build.fix.roles`] and the tree decide what an entry is. This layer never adds a line break
--- that is not in the source.
---
--- A [`Continuation.Cursor`] follows tokens in the order they are written and computes the starting column for a line
--- beginning with a token, based on what was written before. It also records how far each token moved from its source
--- column; a comment that keeps its column moves by that amount.
local Ast = require("lang.ast")
local Blocks = require("internal.build.fix.blocks")
local Lexer = require("lang.lexer")
local Nodes = require("internal.build.fix.nodes")

local record Continuation
  --- A bracket, at the token that opens it.
  record Open
    --- The token that closes it.
    close: integer
    --- Whether it holds one expression and no list of entries.
    single: boolean
    --- Whether it is a parameter list whose first parameter aligns the remaining parameters when it follows the `(`.
    params: boolean
    --- For a parameter list, whether its first parameter is on the line of the `(`.
    inline: boolean
    --- Whether it is an `if` expression, whose `then`, `elseif`, `else` and `end` that begin a line are continuation
    --- lines, level with each other.
    arms: boolean
  end

  --- A table with entries, for the comma it ends with.
  record Table
    close: integer
    --- The last token of its last entry.
    last: integer
  end

  record Plan
    --- The brackets, by the token that opens each.
    opens: {integer: Open}
    --- The tokens that close a bracket.
    closes: {integer: boolean}
    --- The tokens that begin an entry of the bracket they are in: an argument, a table entry, a parameter, the
    --- expression of a parenthesis, an index or a key.
    entries: {integer: boolean}
    --- The tokens in a block header.
    header: {integer: boolean}
    --- The first token and the closing token of a block that has a statement: the pair the cursor enters and
    --- leaves.
    block_opens: {integer: boolean}
    block_closes: {integer: boolean}
    --- The `then`, `elseif` and `else` of an `if` expression.
    mids: {integer: boolean}
    --- The `function` and the `end` of a function written in an expression.
    literal_opens: {integer: boolean}
    literal_closes: {integer: boolean}
    --- The tokens that are the operator of a binary expression.
    operators: {integer: boolean}
    --- The first token of the argument of a call written without parentheses (`f{ ... }`), which is closed
    --- up to the callee.
    sugar: {integer: boolean}
    --- The tokens from the `<` to the `>` of the type parameters of a declaration, whose spacing is the author's.
    bare: {integer: boolean}
    --- The tokens that end a function type with return types that are not in parentheses, after which a `,` is
    --- read as another return type.
    swallows: {integer: boolean}
    tables: {Table}
  end

  --- What the cursor knows of a bracket that is open.
  record Frame
    --- The indentation of the line it was opened on.
    indent: integer
    step: integer
    single: boolean
    --- Whether it is an `if` expression.
    arms: boolean
    --- The column of a parameter list's first parameter, when it follows the `(`.
    mut align: integer?
  end

  --- A function written in an expression that is open.
  record Literal
    depth: integer
    --- The indentation of the line it was opened on.
    base: integer
  end

  record Cursor
    plan: Plan
    levels: Blocks.Levels
    mut brackets: mut {Frame}
    --- The number of brackets that were open when each body was entered: the brackets below belong to the
    --- statement around the body.
    mut floors: mut {integer}
    --- The shift of the statement around each body, to be restored when it ends.
    mut saved: mut {integer}
    mut literals: mut {Literal}
    --- The indentation of the line being written.
    mut indent: integer
    --- How far the statement being written moved from the column it began at.
    mut shift: integer
    --- For each token written, how far it moved from the column it began at.
    mut shifts: mut {integer: integer}
    --- How far the line being written moved: its first token from the column it began at.
    mut row: integer
    --- For each token written, how far the line it was written on moved.
    mut rows: mut {integer: integer}
  end

  --- Returns the plan for the tree in `listed` (a parse without errors).
  of: function(listed: Nodes.Listed): Plan

  --- Returns a cursor at the start of the file.
  start: function(plan: Plan, levels: Blocks.Levels): Cursor

  --- Returns the column for a line that begins with token `t`, given what was written before it.
  column: function(cursor: Cursor, t: integer): integer

  --- Records that token `t` was written at output column `col`, from starting column `x` in the source. `text` is the
  --- written text, and `line_start` is whether it began its line.
  wrote: function(cursor: Cursor, t: integer, col: integer, x: integer, text: string, line_start: boolean)

  --- Returns how far the line containing token `t` moved: the shift of its first token from its source column, or for
  --- an operand that took the line of a moved operator, from that operator's column.
  row_shift: function(cursor: Cursor, t: integer): integer
end

--- The number of columns to indent a level or a continuation line.
local STEP <const>: integer = 2

--- The extra indentation for a line in a block header relative to its statement.
local HEADER <const>: integer = 4

--- The kinds of node whose tokens are a block header (the tokens after the keyword up to the `then` or `do` that
--- opens the body).
local HEADED <const>: {string: boolean} = { While = true, ForNum = true, ForIn = true }

--- The token that closes each bracket.
local CLOSERS <const>: {string: string} = { ["("] = ")", ["["] = "]", ["{"] = "}", ["if"] = "end" }

--- Returns the children of `kids` starting at index `from`.
local function rest(kids: {Ast.Node}, from: integer): {Ast.Node}
  local found: mut {Ast.Node} = {}
  for i = from, #kids do
    local kid = kids[i]
    if kid ~= nil then
      found[#found + 1] = kid
    end
  end
  return found
end

function Continuation.of(listed: Nodes.Listed): Continuation.Plan
  local tokens = listed.chunk.tokens
  local count = Lexer.count(tokens)
  local opens: mut {integer: Continuation.Open} = {}
  local closes: mut {integer: boolean} = {}
  local entries: mut {integer: boolean} = {}
  local header: mut {integer: boolean} = {}
  local block_opens: mut {integer: boolean} = {}
  local block_closes: mut {integer: boolean} = {}
  local literal_opens: mut {integer: boolean} = {}
  local literal_closes: mut {integer: boolean} = {}
  local operators: mut {integer: boolean} = {}
  local sugar: mut {integer: boolean} = {}
  local bare: mut {integer: boolean} = {}
  local mids: mut {integer: boolean} = {}
  local swallows: mut {integer: boolean} = {}
  local tables: mut {Continuation.Table} = {}

  --- Returns true if token `i` has text `text`.
  local function spells(i: integer, text: string): boolean
    return i >= 1 and i <= count and Lexer.text(tokens, i) == text
  end

  --- Marks the tokens `first` to `last` as in a header, or as not.
  local function mark(first: integer, last: integer, value: boolean)
    for i = first, last do
      if value then
        header[i] = true
      else
        header[i] = nil
      end
    end
  end

  --- Records the bracket from `open` (token `text`) to `close`, with entries beginning at `items`. Does nothing if
  --- the tokens do not match the bracket spelling (such as a call written `f{}` or `f""`).
  local function bracket(open: integer, close: integer, text: string, items: {Ast.Node}, single: boolean,
                         params: boolean)
    if not spells(open, text) or not spells(close, CLOSERS[text] or "") or close < open then
      return
    end
    local first = items[1]
    opens[open] = {
      close = close, single = single, params = params,
      inline = first ~= nil and Lexer.y(tokens, first.first) == Lexer.y(tokens, open), arms = text == "if",
    }
    closes[close] = true
    for _, item in ipairs(items) do
      entries[item.first] = true
    end
  end

  --- Returns the children of `kids` with kind `kind`.
  local function of_kind(kids: {Ast.Node}, kind: string): {Ast.Node}
    local found: mut {Ast.Node} = {}
    for _, kid in ipairs(kids) do
      if kid.kind == kind then
        found[#found + 1] = kid
      end
    end
    return found
  end

  --- Returns the body block among `kids`, or nil if `kids` contains no body block.
  local function body_of(kids: {Ast.Node}): Ast.Node?
    return of_kind(kids, "Block")[1]
  end

  --- Notes what the tree says of the node `base`, whose children are `kids`.
  local function note(base: Ast.Node, kids: {Ast.Node})
    local kind = base.kind
    local head = kids[1]
    local generics = of_kind(kids, "TypeParam")
    local first_param, last_param = generics[1], generics[#generics]
    if first_param ~= nil and last_param ~= nil and spells(first_param.first - 1, "<") and
        spells(last_param.last + 1, ">") then
      for i = first_param.first - 1, last_param.last + 1 do
        bare[i] = true
      end
    end
    -- The `must` of `e!` holds no token (an empty range before `e`), and its argument is not sugar.
    local bang = kind == "Call" and head ~= nil and head.last < head.first
    if (kind == "Call" or kind == "MethodCall") and kids[2] ~= nil and not bang then
      local callee_end = (head or base).last + (if kind == "Call" then 1 else 3 end)
      if not spells(callee_end, "(") then
        sugar[callee_end] = true
      end
    end
    if kind == "Block" then
      if #kids > 0 then
        block_opens[base.first] = true
        block_closes[base.last] = true
        -- A body entered inside a header is a statement again, not part of the header.
        if header[base.first] == true then
          mark(base.first, base.last - 1, false)
        end
      end
    elseif kind == "Call" and head ~= nil then
      bracket(head.last + 1, base.last, "(", rest(kids, 2), false, false)
    elseif kind == "MethodCall" and head ~= nil then
      bracket(head.last + 3, base.last, "(", rest(kids, 2), false, false)
    elseif kind == "Table" then
      bracket(base.first, base.last, "{", kids, false, false)
      local last = kids[#kids]
      if last ~= nil then
        tables[#tables + 1] = { close = base.last, last = last.last }
      end
    elseif kind == "Keyed" and head ~= nil then
      bracket(base.first, head.last + 1, "[", { head }, true, false)
    elseif kind == "Index" and head ~= nil then
      local key = kids[2]
      if key ~= nil then
        bracket(head.last + 1, base.last, "[", { key }, true, false)
      end
    elseif kind == "Paren" and head ~= nil then
      bracket(base.first, base.last, "(", { head }, true, false)
    elseif kind == "Fn" or kind == "Method" then
      local params = of_kind(kids, "Param")
      -- A method's parameters open after its name, or after its type parameters if it has any.
      local typeparams = of_kind(kids, "TypeParam")
      local last_typeparam = typeparams[#typeparams]
      local open = base.first
      if kind == "Method" and last_typeparam ~= nil then
        open = last_typeparam.last + 2
      elseif kind == "Method" and head ~= nil then
        open = head.last + 1
      end
      local last = params[#params]
      bracket(open, if last ~= nil then last.last + 1 else open + 1 end, "(", params, false, true)
      local body = body_of(kids)
      if body ~= nil then
        mark(base.first, body.first - 1, true)
      end
    elseif kind == "IfExp" then
      -- The arms after the first begin with an `elseif`, and the value after them with an `else`.
      local last = kids[#kids]
      for i, kid in ipairs(kids) do
        if i > 1 then
          mids[kid.first - 1] = true
        end
      end
      bracket(base.first, base.last, "if", if last ~= nil then { last } else {} end, false, false)
    elseif kind == "ExpArm" then
      if head ~= nil and spells(head.last + 1, "then") then
        mids[head.last + 1] = true
      end
      -- The condition and the value of an arm are entries: each that begins a line is a continuation line.
      if head ~= nil then
        entries[head.first] = true
      end
      local value = kids[2]
      if value ~= nil then
        entries[value.first] = true
      end
    elseif kind == "TypeFunction" then
      -- A return list in parentheses ends at its `)`; one without reads on through a `,`.
      local rets = of_kind(kids, "Rets")[1]
      if rets ~= nil and not spells(rets.first, "(") then
        swallows[base.last] = true
      end
    elseif kind == "FunctionLit" then
      literal_opens[base.first] = true
      literal_closes[base.last] = true
    elseif kind == "Binary" and head ~= nil then
      operators[head.last + 1] = true
    elseif kind == "Arm" then
      local body = body_of(kids)
      if body ~= nil then
        mark(base.first, body.first - 1, true)
      end
    elseif HEADED[kind] == true then
      local body = body_of(kids)
      if body ~= nil then
        mark(base.first + 1, body.first - 1, true)
      end
    elseif kind == "Repeat" then
      local body = body_of(kids)
      if body ~= nil then
        mark(body.last + 1, base.last, true)
      end
    elseif (kind == "LocalFunction" or kind == "Function") and head ~= nil then
      local fn = kids[#kids]
      if fn ~= nil then
        mark(base.first, fn.first - 1, true)
      end
    end
  end

  -- A node is read before its children, so a body nested in a header unmarks its own tokens after the header
  -- marked them.
  for at, node in ipairs(listed.nodes) do
    note(node, listed.kids[at]!)
  end

  return {
    opens = opens, closes = closes, entries = entries, header = header, block_opens = block_opens,
    block_closes = block_closes, literal_opens = literal_opens, literal_closes = literal_closes,
    operators = operators, sugar = sugar, bare = bare, swallows = swallows, tables = tables, mids = mids,
  }
end

function Continuation.start(plan: Continuation.Plan, levels: Blocks.Levels): Continuation.Cursor
  return {
    plan = plan, levels = levels, brackets = {}, floors = {}, saved = {}, literals = {}, indent = 0, shift = 0,
    shifts = {}, row = 0, rows = {},
  }
end

--- Returns the column of a statement nested `depth` bodies deep: two columns per body, counted from the line of the
--- innermost open function written in an expression.
local function margin(cursor: Continuation.Cursor, depth: integer): integer
  for i = #cursor.literals, 1, -1 do
    local literal = cursor.literals[i]
    if literal ~= nil and depth > literal.depth then
      return literal.base + STEP * (depth - literal.depth)
    end
  end
  return STEP * depth
end

function Continuation.column(cursor: Continuation.Cursor, t: integer): integer
  local plan, levels = cursor.plan, cursor.levels
  local depth = levels.depths[t] or 0
  if levels.starts[t] == true then
    if plan.literal_closes[t] == true then
      local literal = cursor.literals[#cursor.literals]
      if literal ~= nil then
        return literal.base
      end
    end
    return margin(cursor, depth)
  end
  local top = cursor.brackets[#cursor.brackets]
  if top == nil or #cursor.brackets <= (cursor.floors[#cursor.floors] or 0) then
    return margin(cursor, depth) + (if plan.header[t] == true then HEADER else STEP end)
  end
  if plan.closes[t] == true or plan.mids[t] == true then
    return top.indent + (if top.arms then STEP else 0 end)
  end
  local base = top.align or (top.indent + top.step)
  if plan.entries[t] == true or top.single then
    return base
  end
  return base + STEP
end

function Continuation.wrote(cursor: Continuation.Cursor, t: integer, col: integer, x: integer, text: string,
                            line_start: boolean)
  local plan, levels = cursor.plan, cursor.levels
  if line_start then
    cursor.indent = col
    cursor.row = col - (x - 1)
  end
  cursor.shifts[t] = col - (x - 1)
  cursor.rows[t] = cursor.row
  -- A token with a line break (such as a long string) ends on a line whose bytes come from the source and whose
  -- indentation is its own.
  local last_line = text:match("\n([^\n]*)$")
  if last_line ~= nil then
    cursor.indent = #(last_line:match("^[ \t]*") or "")
    cursor.row = 0
  end
  if plan.block_closes[t] == true then
    local floor = table.remove(cursor.floors)
    local shift = table.remove(cursor.saved)
    if floor ~= nil and shift ~= nil then
      cursor.shift = shift
    end
  end
  if plan.literal_closes[t] == true then
    table.remove(cursor.literals)
  end
  if plan.closes[t] == true then
    table.remove(cursor.brackets)
  end
  if plan.block_opens[t] == true then
    cursor.floors[#cursor.floors + 1] = #cursor.brackets
    cursor.saved[#cursor.saved + 1] = cursor.shift
  end
  if levels.starts[t] == true and levels.anchors[t] == nil then
    cursor.shift = col - (x - 1)
  end
  local open = plan.opens[t]
  if open ~= nil then
    local frame: Continuation.Frame = {
      indent = cursor.indent, step = if plan.header[t] == true then HEADER else STEP end, single = open.single,
      arms = open.arms,
      align = nil,
    }
    if open.params and open.inline then
      frame.align = col + #text
    end
    cursor.brackets[#cursor.brackets + 1] = frame
  end
  if plan.literal_opens[t] == true then
    cursor.literals[#cursor.literals + 1] = { depth = levels.depths[t] or 0, base = cursor.indent }
  end
end

function Continuation.row_shift(cursor: Continuation.Cursor, t: integer): integer
  return cursor.rows[t] or 0
end

return Continuation
