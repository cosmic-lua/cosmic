--- Checks whether two Teal sources are equivalent. This check stands between [`internal.build.fix.layout`] and
--- writing a file to disk. If a layout passes the golden cases but loses a token, moves a comment across code, or
--- changes what the parser reads, this check catches it on the formatted file and leaves the file on disk unchanged.
---
--- Two sources are equivalent when all of these hold:
--- - The tokens, in order, have the same kind and bytes, except for a trailing comma before a `Table`'s closing `}`
---   (identified by the syntax tree) and a `;` that ends a statement (which the layout deletes).
--- - The comments are identical in order, byte for byte, and each follows the same number of tokens. A comment that
---   stood before a binary operator beginning a line follows that operator once the layout moves the operator behind
---   the preceding code, so one more token may precede that comment.
--- - Each comment that belongs to a doc comment (the run of comments on the lines immediately before a declaration's
---   first token, as [`lang.parser`] reads it) still belongs to one, and no other comment becomes part of a doc
---   comment. This catches a layout that separates a doc comment from its declaration or joins another comment to a
---   declaration.
--- - The syntax tree is the same ([`lang.ast_dump`]: the kind and fields of every node, ignoring source positions).
--- - The `#!` line is the same.
---
--- Whitespace, blank lines and breaks are for the layout to change. This check ignores them.
local Ast = require("lang.ast")
local Dump = require("lang.ast_dump")
local Lexer = require("lang.lexer")
local Nodes = require("internal.build.fix.nodes")
local Parser = require("lang.parser")
local plural = require("lang.plural")

local record Equiv
  --- A comment in a source: its bytes and the number of tokens before it, excluding trailing commas in tables.
  record Remark
    text: string
    before: integer
    --- The token the comment is kept on: the first token after it.
    on: integer
    --- True if the comment is part of the doc comment for the node starting at `on`.
    doc: boolean
    y: integer
    x: integer
  end

  --- The parts of a source that are compared.
  record Side
    --- The first lexical or syntax error as `name:line:column: message`, or "" if there are no errors.
    trouble: string
    shebang: string?
    tokens: Lexer.Tokens
    --- Indices of the tokens that count: all except trailing commas in tables and `;` that end statements.
    mut kept: {integer}
    mut comments: {Remark}
    --- The binary operators, by token.
    mut operators: {integer: boolean}
    --- The tree without places ([`lang.ast_dump`]), or "" if the source does not parse.
    mut shape: string
  end

  --- Reads `source` in `dialect` and returns its comparison data. `name` is the file name used in error messages.
  read: function(source: string, name: string, dialect: Ast.Dialect): Side

  --- Returns why `after` differs from `before`, or nil if they match. `before` must parse; an `after` that does not
  --- parse counts as a difference.
  difference: function(before: Side, after: Side): string?

  --- Returns the set of token indices in `listed` that begin a node for which [`lang.parser`] reads a doc comment. A
  --- comment run immediately before such a token is its doc comment.
  documented: function(listed: Nodes.Listed): {integer: boolean}
end

--- Node kinds for which [`lang.parser`] reads a doc comment from the comments just before their first token.
local DOCUMENTED <const>: {string: boolean} = {
  Local = true, LocalFunction = true, Function = true, Record = true, Interface = true, Class = true, Enum = true,
  Alias = true, Import = true, FieldDecl = true, Method = true, EnumValue = true,
}

--- Returns the index of the first comment in the doc comment kept on token `i`, or the count of comments if there is
--- no doc comment. [`lang.parser`] reads a doc comment as the run on the lines just before token `i`. Each comment is
--- on its own line, not at the end of a line of code.
local function doc_start(tokens: Lexer.Tokens, i: integer, comments: {Lexer.Comment}): integer
  local line = Lexer.y(tokens, i) - 1
  local floor = if i > 1 then Lexer.yend(tokens, i - 1) else 0 end
  local from = #comments + 1
  for k = #comments, 1, -1 do
    local comment = comments[k]!
    if comment.y ~= line or comment.y <= floor then
      break
    end
    from = k
    line = line - 1
  end
  return from
end

function Equiv.documented(listed: Nodes.Listed): {integer: boolean}
  local documented: mut {integer: boolean} = {}
  for _, node in ipairs(listed.nodes) do
    if DOCUMENTED[node.kind] == true then
      documented[node.first] = true
    end
  end
  return documented
end

function Equiv.read(source: string, name: string, dialect: Ast.Dialect): Equiv.Side
  local lexed = Lexer.lex(source, name)
  local parsed = Parser.parse(lexed, name, dialect)
  local tokens = lexed.tokens
  local count = Lexer.count(tokens)
  local trouble = ""
  local first = parsed.errors[1]
  if first ~= nil then
    trouble = string.format("%s:%d:%d: %s", name, first.y, first.x, first.msg)
  end
  local shebang: string? = nil
  if source:sub(1, 2) == "#!" then
    shebang = source:sub(1, (source:find("[\r\n]", 3) or (#source + 1)) - 1)
  end
  local side: Equiv.Side = {
    trouble = trouble, shebang = shebang, tokens = tokens, kept = {}, comments = {}, operators = {}, shape = "",
  }
  if first ~= nil then
    return side
  end

  local dropped: mut {integer: boolean} = {}
  local operators: mut {integer: boolean} = {}
  local documented: mut {integer: boolean} = {}
  local queue: mut {Ast.Node} = { parsed.chunk }
  for _, node in ipairs(queue) do
    local base = node
    local kids: mut {Ast.Node} = {}
    Ast.children(node, function(child: Ast.Node)
      kids[#kids + 1] = child
      queue[#queue + 1] = child
    end)
    local head = kids[1]
    if DOCUMENTED[base.kind] == true then
      documented[base.first] = true
    end
    if base.kind == "Table" and base.last > base.first + 1 and Lexer.text(tokens, base.last - 1) == "," then
      dropped[base.last - 1] = true
    elseif base.kind == "Binary" and head ~= nil then
      -- Read only for an operator that has a comment kept on it. Because a comment ends its line, the token after it
      -- always begins the next line, so no line check is needed.
      operators[head.last + 1] = true
    end
  end

  local kept: mut {integer} = {}
  local comments: mut {Equiv.Remark} = {}
  for i = 1, count do
    local here = tokens.comments[i] or {}
    local from = if documented[i] == true then doc_start(tokens, i, here) else #here + 1 end
    for k, comment in ipairs(here) do
      comments[#comments + 1] = {
        text = comment.text, before = #kept, on = i, doc = k >= from, y = comment.y, x = comment.x,
      }
    end
    -- A `;` ends a statement and is not part of the tree; the layout deletes it.
    if dropped[i] ~= true and tokens.kind[i] ~= ";" then
      kept[#kept + 1] = i
    end
  end
  side.kept = kept
  side.comments = comments
  side.operators = operators
  side.shape = Dump.dump(parsed.chunk)
  return side
end

--- Returns the position of token `i` in `side` for a message.
local function place(side: Equiv.Side, i: integer): string
  return string.format("%d:%d", Lexer.y(side.tokens, i), Lexer.x(side.tokens, i))
end

--- Formats token `i` of `side` for a message.
local function shown(side: Equiv.Side, i: integer): string
  local text = Lexer.text(side.tokens, i)
  if #text > 40 then
    text = text:sub(1, 37) .. "..."
  end
  return string.format("%q", text)
end

--- Returns a window of `a` and `b` around the first byte where they differ.
local function window(a: string, b: string): string
  local at = 1
  local limit = math.min(#a, #b)
  while at <= limit and a:byte(at) == b:byte(at) do
    at = at + 1
  end
  local from = math.max(1, at - 30)
  return string.format("%q against %q", a:sub(from, at + 30), b:sub(from, at + 30))
end

--- Returns true if token `i` of `before` and token `j` of `after` have the same kind and bytes.
local function alike(before: Equiv.Side, i: integer?, after: Equiv.Side, j: integer?): boolean
  if i == nil or j == nil then
    return false
  end
  return Lexer.kind(before.tokens, i) == Lexer.kind(after.tokens, j) and
    Lexer.text(before.tokens, i) == Lexer.text(after.tokens, j)
end

--- Returns why the tokens of `before` and `after` differ, or nil if they match.
local function tokens_differ(before: Equiv.Side, after: Equiv.Side): string?
  local a, b = before.kept, after.kept
  for k = 1, math.max(#a, #b) do
    local i, j = a[k], b[k]
    if i == nil or j == nil then
      if i == nil and j ~= nil then
        return string.format("a token was added at %s: %s", place(after, j), shown(after, j))
      end
      return string.format("the token at %s was lost: %s", place(before, i or 1), shown(before, i or 1))
    end
    if not alike(before, i, after, j) then
      -- One token more or fewer, the rest the same.
      if alike(before, a[k + 1], after, j) then
        return string.format("the token at %s was lost: %s", place(before, i), shown(before, i))
      elseif alike(before, i, after, b[k + 1]) then
        return string.format("a token was added at %s: %s", place(after, j), shown(after, j))
      end
      return string.format("the token at %s, %s, is %s at %s", place(before, i), shown(before, i), shown(after, j),
        place(after, j))
    end
  end
  return nil
end

--- Returns why the comments of `before` and `after` differ, or nil if they match.
local function comments_differ(before: Equiv.Side, after: Equiv.Side): string?
  local a, b = before.comments, after.comments
  for k = 1, math.max(#a, #b) do
    local was, now = a[k], b[k]
    if was == nil and now ~= nil then
      return string.format("a comment was added at %d:%d", now.y, now.x)
    elseif was ~= nil and now == nil then
      return string.format("the comment at %d:%d was lost", was.y, was.x)
    elseif was ~= nil and now ~= nil then
      if was.text ~= now.text then
        return string.format("the comment at %d:%d changed: %s", was.y, was.x, window(was.text, now.text))
      end
      if was.doc ~= now.doc then
        return string.format("the comment at %d:%d %s", was.y, was.x,
          if was.doc then "is no longer part of a doc comment" else "is now part of a doc comment" end)
      end
      -- The comment now follows an operator it preceded before formatting, because the operator moved after the
      -- preceding code.
      local moved = before.operators[was.on] == true and now.before == was.before + 1
      if now.before ~= was.before and not moved then
        return string.format("the comment at %d:%d comes after %s, where it came after %d", was.y, was.x,
          plural.count(now.before, "token"), was.before)
      end
    end
  end
  return nil
end

function Equiv.difference(before: Equiv.Side, after: Equiv.Side): string?
  if before.trouble ~= "" then
    return "the source does not parse: " .. before.trouble
  end
  if after.trouble ~= "" then
    return "the layout does not parse: " .. after.trouble
  end
  if before.shebang ~= after.shebang then
    return "the #! line changed"
  end
  local why = tokens_differ(before, after) or comments_differ(before, after)
  if why ~= nil then
    return why
  end
  if before.shape ~= after.shape then
    return "the syntax tree changed: " .. window(before.shape, after.shape)
  end
  return nil
end

return Equiv
