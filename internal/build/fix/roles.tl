--- Assigns a role to each token of a parsed source. This is the second layer of the Teal formatter, between
--- [`internal.build.fix.trivia`] (the stream of tokens and comments) and [`internal.build.fix.layout`] (which writes
--- them).
---
--- A role is decided from the syntax tree, never from neighbouring tokens. One token kind can have several roles: the
--- `-` of `a - b` and of `-b`, the `(` of a call and of a parenthesized expression, the `:` of a type and of a method
--- call, and the `<` of a comparison, an attribute and a type parameter list. A node does not record its operator, so
--- the walk finds it by position: the token after the left operand of a `Binary`, the first token of a `Unary`, or
--- the token after the object of a `Field` or a `MethodCall`.
---
--- A token inside a type (an [`Ast.Type`], a return list or a parameter of a function type) takes the role `word` and
--- belongs to a region, identified by the first token of the outermost type that holds it. The layout keeps the
--- author's spacing between two tokens in the same region, because type spelling is not laid out yet.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Nodes = require("internal.build.fix.nodes")

local record Roles
  --- The part a token plays in the spacing of its line. Each role is tight or loose before it and after it: the
  --- layout of a line is those two choices at every pair of neighbours.
  enum Role
    -- an operator, keyword, name, literal or any token that is spaced from both neighbours
    "word"
    -- `,`, and a `;` that is kept: tight before
    "comma"
    -- `:` of a declaration, a parameter or a return list: tight before
    "colon"
    -- `?` of an optional parameter or field: tight before
    "question"
    -- `.` of a field or a path: tight on both sides
    "dot"
    -- `:` of a method call: tight on both sides
    "method_colon"
    -- `(` of a call, a parameter list or an `import`: tight on both sides
    "call_open"
    -- `(` of a parenthesized expression: tight after
    "group_open"
    -- any `)`: tight before
    "paren_close"
    -- the operator of a `Unary` other than `not`, and the `...` of a `Spread`: tight after
    "unary"
    -- `[` and `]` of an index: tight on both sides
    "index_open"
    "index_close"
    -- `[` and `]` of a table key or a field name: tight inside
    "key_open"
    "key_close"
    -- `[` of an index that begins with a long string, which a `[[` would join: tight before, loose after. Its `]`
    -- and both brackets of a key like that are `word`s.
    "wide_open"
    -- `{` and `}` of a table with entries: loose inside
    "table_open"
    "table_close"
    -- `{` and `}` of a table with no entries: tight inside
    "empty_open"
    "empty_close"
    -- `<` and `>` of an attribute: tight inside
    "attr_open"
    "attr_close"
    -- `<` and `>` of a type parameter list: tight on both sides
    "angle_open"
    "angle_close"
  end

  record Roled
    --- The role of each token, indexed as in [`Lexer.Tokens`]. `$EOF$` has the role `word`.
    roles: {Role}
    --- The index of the first token of the outermost type that holds each token, or 0 if the token is not in a type.
    regions: {integer}
    --- The first token index of each region that is the body of a record, interface or enum. Every line of these
    --- bodies, including the first, is kept as the author wrote it.
    bodies: {integer: boolean}
  end

  --- Returns the token roles for the tree in `listed`, which is a parse without errors.
  of: function(listed: Nodes.Listed): Roled

  --- Returns the role of token `i` in `roled`.
  role: function(roled: Roled, i: integer): Role

  --- Returns the region of token `i` in `roled`.
  region: function(roled: Roled, i: integer): integer

  --- Returns true if token `i` in `roled` continues the region of `previous` (0 if there is no previous token). This
  --- is true when both tokens are in the same region, or when `i` is in the body of a record, interface or enum
  --- (which no preceding token begins).
  continues: function(roled: Roled, i: integer, previous: integer): boolean

  --- Returns true if token `i` in `roled` is in the body of a record, interface or enum.
  in_body: function(roled: Roled, i: integer): boolean
end

--- Roles determined by token text alone, for tokens whose role the tree does not change. The tree walk sets the
--- others.
local TEXT_ROLES <const>: {string: Roles.Role} = {
  [","] = "comma", [":"] = "colon", ["?"] = "question", ["."] = "dot", ["("] = "call_open", [")"] = "paren_close",
  -- A `;` that is kept closes on the statement before it, as a comma does on its item.
  [";"] = "comma",
  -- The `!` of `e!` closes on `e`, as a call's `)` does.
  ["!"] = "paren_close",
}

--- The kinds of node that are members of a record, an interface or an enum.
local MEMBER_KINDS <const>: {string: boolean} = {
  FieldDecl = true, Record = true, Interface = true, Enum = true, Alias = true, Import = true, Userdata = true,
  Error = true, EnumValue = true,
}

--- Returns the first and last token indices of the members in `kids`, the children of a declaration whose body is
--- kept as the author wrote it (a record or an enum, where field or value alignment is the author's). Returns an
--- empty table if the body has no members or contains code (a method or a class).
local function body_of(kids: {Ast.Node}): {integer}
  local members: mut {Ast.Node} = {}
  local code: mut {string} = {}
  for _, base in ipairs(kids) do
    if base.kind == "Method" or base.kind == "Class" then
      code[#code + 1] = base.kind
    elseif MEMBER_KINDS[base.kind] == true then
      members[#members + 1] = base
    end
  end
  local first, last = members[1], members[#members]
  if #code > 0 or first == nil or last == nil then
    return {}
  end
  return { first.first, last.last }
end

--- The kinds of node that are types, whose tokens form a region.
local TYPE_KINDS <const>: {string: boolean} = {
  TypeName = true, TypeBool = true, TypeString = true, TypeNil = true, TypeError = true, TypeArray = true, TypeMap = true, TypeRecord = true,
  TypeUnion = true, TypeOptional = true, TypeMut = true, TypeFunction = true, PType = true,
  Rets = true,
}

function Roles.of(listed: Nodes.Listed): Roles.Roled
  local tokens = listed.chunk.tokens
  local count = Lexer.count(tokens)
  -- Sparse while the tree is walked; the arrays are filled in token order at the end.
  local set: mut {integer: Roles.Role} = {}
  local region_of: mut {integer: integer} = {}

  --- Gives token `i` the role `role` if its text is `text`. A recovered parse, or a `>>` that closes two lists of
  --- type arguments, leaves a different token at `i`.
  local function mark(i: integer, text: string, role: Roles.Role)
    if i >= 1 and i <= count and Lexer.text(tokens, i) == text then
      set[i] = role
    end
  end

  --- Marks the brackets of an index or key. `open` and `close` are the tokens of the `[` and the `]`, and the key
  --- begins at `key`. When the key begins with a long string, the brackets stand off from it and `wide` is the role
  --- of `[`.
  local function mark_brackets(open: integer, close: integer, key: integer, narrow_open: Roles.Role,
                               narrow_close: Roles.Role, wide: Roles.Role)
    if key <= count and Lexer.kind(tokens, key) == "string" and Lexer.text(tokens, key):sub(1, 1) == "[" then
      mark(open, "[", wide)
      mark(close, "]", "word")
    else
      mark(open, "[", narrow_open)
      mark(close, "]", narrow_close)
    end
  end

  --- Records the token roles that node `base` (with children `kids`) decides. Most are of its own tokens, which are
  --- in none of its children. The others are the brackets in a field's name, which is its first child, and the `<`
  --- and `>` around a list of type parameters. It does not read the node's own fields: the node's kind, tokens and
  --- child order provide what is needed.
  local function note(base: Ast.Node, kids: {Ast.Node})
    local kind = base.kind
    local head = kids[1]
    local first = if head == nil then nil else head end
    local second = kids[2]
    local next_one = if second == nil then nil else second end
    if kind == "Paren" then
      mark(base.first, "(", "group_open")
    elseif kind == "MethodCall" then
      if first ~= nil then
        mark(first.last + 1, ":", "method_colon")
      end
    elseif kind == "Index" then
      if first ~= nil and next_one ~= nil then
        mark_brackets(first.last + 1, base.last, next_one.first, "index_open", "index_close", "wide_open")
      end
    elseif kind == "Keyed" then
      if first ~= nil then
        mark_brackets(base.first, first.last + 1, first.first, "key_open", "key_close", "word")
      end
    elseif kind == "Table" then
      local empty = base.last == base.first + 1
      mark(base.first, "{", if empty then "empty_open" else "table_open" end)
      mark(base.last, "}", if empty then "empty_close" else "table_close" end)
    elseif kind == "Unary" then
      if Lexer.text(tokens, base.first) ~= "not" then
        set[base.first] = "unary"
      end
    elseif kind == "Spread" then
      set[base.first] = "unary"
    elseif kind == "Binding" then
      if base.last == base.first + 3 then
        mark(base.last - 2, "<", "attr_open")
        mark(base.last, ">", "attr_close")
      end
    elseif kind == "FieldDecl" then
      -- The name is the first child; a bracketed name is a `[`, a string and a `]`.
      if first ~= nil and first.last == first.first + 2 then
        mark_brackets(first.first, first.last, first.first + 1, "key_open", "key_close", "word")
      end
    elseif kind == "TypeParam" then
      -- The list's first parameter follows the `<` and its last precedes the `>`.
      mark(base.first - 1, "<", "angle_open")
      mark(base.last + 1, ">", "angle_close")
    end
  end

  -- The children of each declaration whose body is kept, outermost first.
  local bodies: mut {{Ast.Node}} = {}
  -- Indexed by position in `listed.nodes`: true if the node is a type or inside a type. A node inside a type belongs
  -- to that type's region.
  local typed: mut {boolean} = {}
  for at, base in ipairs(listed.nodes) do
    local within = typed[listed.parents[at] or 0] == true
    typed[at] = within or TYPE_KINDS[base.kind] == true
    if within then continue end
    if typed[at] == true then
      -- The parentheses of a parenthesized type, `(T | U)`, do not belong to any node, so include them.
      local first, last = base.first, base.last
      while first > 1 and last < count and Lexer.text(tokens, first - 1) == "(" and
          Lexer.text(tokens, last + 1) == ")" do
        first, last = first - 1, last + 1
      end
      for i = first, last do
        region_of[i] = first
      end
    else
      local kids = listed.kids[at]!
      note(base, kids)
      if base.kind == "Record" or base.kind == "Interface" or base.kind == "Enum" then
        bodies[#bodies + 1] = kids
      end
    end
  end

  -- A body is a single region that no type inside it splits. A nested body belongs to the outer body's region.
  local verbatim: mut {integer: boolean} = {}
  local held: mut {integer: boolean} = {}
  for _, kids in ipairs(bodies) do
    local span = body_of(kids)
    local first, last = span[1], span[2]
    if first ~= nil and last ~= nil and held[first] ~= true then
      for i = first, math.min(last, count) do
        region_of[i] = first
        held[i] = true
      end
      verbatim[first] = true
    end
  end

  local roles: mut {Roles.Role} = {}
  local regions: mut {integer} = {}
  for i = 1, count do
    local region = region_of[i] or 0
    regions[#regions + 1] = region
    roles[#roles + 1] = if region ~= 0 then "word" else set[i] or TEXT_ROLES[Lexer.text(tokens, i)] or "word" end
  end
  return { roles = roles, regions = regions, bodies = verbatim }
end

function Roles.role(roled: Roles.Roled, i: integer): Roles.Role
  return roled.roles[i] or "word"
end

function Roles.region(roled: Roles.Roled, i: integer): integer
  return roled.regions[i] or 0
end

function Roles.in_body(roled: Roles.Roled, i: integer): boolean
  local region = Roles.region(roled, i)
  return region ~= 0 and roled.bodies[region] == true
end

function Roles.continues(roled: Roles.Roled, i: integer, previous: integer): boolean
  local region = Roles.region(roled, i)
  return region ~= 0 and (roled.bodies[region] == true or (previous ~= 0 and region == Roles.region(roled, previous)))
end

return Roles
