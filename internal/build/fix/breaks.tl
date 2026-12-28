--- Determines the line breaks that the layout adds to a Teal source. This fifth layer of the Teal formatter reads the
--- syntax tree and finds where a line must begin even though the source has no break there.
--- [`internal.build.fix.layout`] writes the lines and asks this layer when it reaches a block.
---
--- Every break in the source is kept. A break is added only before a token in this plan, in two cases:
--- - a statement that follows another on the same line begins a line of its own (`a = 1 b = 2`);
--- - a block is opened to its full form unless it stays on one line, so the first statement of each body and each
---   word that ends a body (`elseif`, `else`, `end`, `until`) begins a line. The blocks are the bodies of `if`,
---   `while`, `for`, `do`, `repeat`, a named function, a function written in an expression and a method.
---
--- A block that has any of those tokens on the same line as the code before it is judged when the layout reaches its
--- first statement (after the surrounding statement has moved, and an inner block is judged where it lands). It stays
--- as it is when all of the following hold, and is otherwise opened:
--- - it is not a `for` loop (a `for` body begins its own line, so a loop that prints each item reads as three lines;
---   a `for` in code written as it stands, below, is left as it is);
--- - the whole block from its first statement on is on one line in the source (and each piece shares that line);
--- - each body holds at most one statement, that statement is not a block (an `if`, loop, `do`, `repeat`, function,
---   or declaration), and an `if` has at most two branches;
--- - every block inside it (a function written in an expression) meets the same conditions (except those written as
---   they stand, below);
--- - the layout writes it to end by column 100 (bytes).
---
--- Some code is written as it stands, with no break added in it and no width limit applied:
--- - an `if` expression and everything in it, including a function written in it (it keeps the breaks from the
---   source, and one written on a single line stays on one line);
--- - a record, interface, class or enum written on one line, and everything in it: its members stay on the line they
---   share, and no method in it is opened. A declaration that spans lines is not frozen, and a method in it is judged
---   like any other function. A declaration is not a block statement: a block that holds one on its line stays on it.
---
--- Widths are counted in bytes, with each multibyte character counting for its byte length.
local Lexer = require("lang.lexer")
local Nodes = require("internal.build.fix.nodes")

local record Breaks
  --- A block, at the first of its pieces.
  record Construct
    --- The tokens that begin a line when it is opened, in order: the first statement of each body that has one and
    --- the token that ends each body.
    pieces: {integer}
    --- The last token of the construct.
    last: integer
    --- Whether any piece is on the same line as the code before it in the source.
    shares: boolean
    --- Whether every piece is on the same line as the code before it, and the construct from its first piece to its
    --- last token is on one line.
    inline: boolean
    --- Whether its bodies and the blocks inside it have the shape allowed for a one-line block.
    mut flat: boolean
  end

  record Plan
    --- The statements that follow another on their line: a break is due before each.
    parted: {integer: boolean}
    --- The blocks, by the index of their first piece.
    constructs: {integer: Construct}
  end

  --- Returns the break plan for `listed` (a parse without errors).
  of: function(listed: Nodes.Listed): Plan

  --- Returns true if `construct` is opened, given `end_col`, the ending column if written on one line (`end_col` is
  --- read only when `construct` is inline and flat). Only a construct with a piece that shares its line is opened.
  opens: function(construct: Construct, end_col: integer): boolean

  --- Returns the tokens before which a break may be added, regardless of what the layout decides: statements that
  --- follow another on the same line and the pieces of every block.
  candidates: function(plan: Plan): {integer: boolean}
end

--- The column by which a block on one line ends, counted in bytes (not characters or display cells), so that a line
--- of text with multibyte characters ends earlier than it looks.
local WIDTH <const>: integer = 100

--- The kinds of statement that are a block of their own: a block that holds one is opened. A declaration is not among
--- them: a record, interface, class or enum written on one line stays on it.
local BLOCK_STATEMENTS <const>: {string: boolean} = {
  If = true, While = true, Repeat = true, Do = true, ForNum = true, ForIn = true, LocalFunction = true,
  Function = true,
}

--- The kinds of node written as they are, when on one line, with all they hold.
local DECLARATIONS <const>: {string: boolean} = { Record = true, Interface = true, Class = true, Enum = true }

--- Returns the index in `listed` of the `Block` child of the node at `at`, or nil if it has none.
local function body_of(listed: Nodes.Listed, at: integer): integer?
  for k, kid in ipairs(listed.kids[at]!) do
    if kid.kind == "Block" then
      return listed.firsts[at]! + k - 1
    end
  end
  return nil
end

function Breaks.of(listed: Nodes.Listed): Breaks.Plan
  local tokens = listed.chunk.tokens
  local parted: mut {integer: boolean} = {}
  local constructs: mut {integer: Breaks.Construct} = {}

  --- Returns true if token `t` is on the line where the token before it ends.
  local function shares(t: integer): boolean
    return t > 1 and Lexer.y(tokens, t) == Lexer.yend(tokens, t - 1)
  end

  -- Children come after their parent in the list; each block's `flat` is settled walking backward. Indexed by node
  -- position: each node's construct (`made`), and whether it or a block inside it is not flat (`spoilt`).
  local made: mut {integer: Breaks.Construct} = {}
  local spoilt: mut {integer: boolean} = {}
  -- Indexed by node position: whether what the node holds is written as it stands.
  local freezes: mut {boolean} = {}

  --- Records the construct for the node at `at`. `bodies` holds the indices of all its bodies; `last` is its last
  --- token.
  local function construct(at: integer, bodies: {integer}, last: integer, branches: integer, always: boolean)
    local pieces: mut {integer} = {}
    local shaped = branches <= 2 and not always
    for _, body in ipairs(bodies) do
      local stats = listed.kids[body]!
      local first = stats[1]
      if first ~= nil then
        pieces[#pieces + 1] = first.first
        if #stats > 1 or BLOCK_STATEMENTS[first.kind] == true then
          shaped = false
        end
      end
      pieces[#pieces + 1] = listed.nodes[body]!.last
    end
    local head = pieces[1]
    if head == nil then
      return
    end
    local sharing = 0
    for _, piece in ipairs(pieces) do
      if shares(piece) then
        sharing = sharing + 1
      end
    end
    made[at] = {
      pieces = pieces, last = last, shares = sharing > 0,
      inline = sharing == #pieces and Lexer.y(tokens, head) == Lexer.yend(tokens, last), flat = shaped,
    }
    if not shaped then
      spoilt[at] = true
    end
  end

  for at, node in ipairs(listed.nodes) do
    local kids = listed.kids[at]!
    local frozen = freezes[listed.parents[at] or 0] == true
    -- The nodes below an `if` expression, or a declaration on one line, are written as they stand.
    freezes[at] = frozen or node.kind == "IfExp" or
      (DECLARATIONS[node.kind] == true and Lexer.y(tokens, node.first) == Lexer.yend(tokens, node.last))
    local kind = if frozen then "" else node.kind end
    if kind == "Block" then
      for i = 2, #kids do
        local stat = kids[i]
        local first = if stat == nil then 0 else stat.first end
        if first > 0 and shares(first) then
          parted[first] = true
        end
      end
    elseif kind == "If" then
      local bodies: mut {integer} = {}
      for k, kid in ipairs(kids) do
        local place = listed.firsts[at]! + k - 1
        local body = if kid.kind == "Arm" then body_of(listed, place) elseif kid.kind == "Block" then place else nil end
        if body ~= nil then
          bodies[#bodies + 1] = body
        end
      end
      construct(at, bodies, node.last, #bodies, false)
    elseif kind == "While" or kind == "ForNum" or kind == "ForIn" or kind == "Do" or kind == "Repeat" or
        kind == "Method" then
      local body = body_of(listed, at)
      if body ~= nil then
        construct(at, { body }, node.last, 1, kind == "ForNum" or kind == "ForIn")
      end
    elseif kind == "LocalFunction" or kind == "Function" or kind == "FunctionLit" then
      for k, kid in ipairs(kids) do
        local body = if kid.kind == "Fn" then body_of(listed, listed.firsts[at]! + k - 1) else nil end
        if body ~= nil then
          construct(at, { body }, node.last, 1, false)
        end
      end
    end
  end

  -- A construct is not flat if it or a block inside it is not.
  local bad: mut {integer: boolean} = {}
  for at = #listed.nodes, 1, -1 do
    if spoilt[at] == true then
      bad[at] = true
    end
    local parent = listed.parents[at] or 0
    if bad[at] == true and parent > 0 then
      bad[parent] = true
    end
    local one = made[at]
    if one ~= nil then
      one.flat = bad[at] ~= true
      constructs[one.pieces[1] or 0] = one
    end
  end
  return { parted = parted, constructs = constructs }
end

function Breaks.opens(construct: Breaks.Construct, end_col: integer): boolean
  if not construct.shares then
    return false
  end
  return not (construct.inline and construct.flat and end_col <= WIDTH)
end

function Breaks.candidates(plan: Breaks.Plan): {integer: boolean}
  local found: mut {integer: boolean} = {}
  for t, _ in pairs(plan.parted) do
    found[t] = true
  end
  for _, one in pairs(plan.constructs) do
    for _, piece in ipairs(one.pieces) do
      found[piece] = true
    end
  end
  return found
end

return Breaks
