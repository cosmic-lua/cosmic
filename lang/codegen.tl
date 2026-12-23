--- The code generator of the new checker's grammar:
--- the syntax tree [`lang.parser`] builds, written as Lua.
---
--- A statement on source line N lands on line N, types are erased, and every construct is written in one layout: the
--- same indent, the same `; ` between statements on a line, a trailing `,` in a table that spans lines,
--- `type(x) == "string"` for `x is string`. A node is placed at the line of its operator token for a binary operator, a
--- field, an index, a call and a test, and of its first token for the rest. No comment and no type is written.
--- A `;` that ends a statement is no node of the tree and is not written, except where the next
--- statement begins a line with `(`, which would otherwise continue it.
---
--- Where a plain respelling would not be Lua, or not what the program means, this writes what it means:
---
--- * A `-` before a `-` gets a space, as `--` begins a comment.
--- * A test whose type is on a later line than its value is not broken inside the quotes of the type.
--- * A test of a union through an alias is a test for each member as what the member stands for (a named member is
---   not tested for a table), and a value that is no name is evaluated once, in a function called on the spot.
---   An alias of `integer`, `true` or `false` tests for that.
--- * An operand of a comparison that is a test is in parentheses.
--- * An `if` expression is `c and a or b` only where every value is truthy ([`Codegen.Inputs`]'s `truthy`). Otherwise,
---   as the one value of a `local`, a plain assignment to a name or a `return`, it is an `if` statement that assigns or
---   returns in each arm; anywhere else it is a function called on the spot. Both are right for a value that is false
---   or nil.
--- * A method call `v:m(...)` of a record's function, which a value of the record does not hold, is the call
---   `R.m(v, ...)` on the record's table ([`Codegen.Inputs`]'s `receivers`); a receiver that is a call is in parentheses.
--- * A `return` that ends a loop a `continue` jumps to the end of is `do return ... end`, since a label may not follow
---   a `return`.
--- * A field, a key or a function of a record named `goto` or `global`, which Lua 5.5 reserves, is
---   `x["goto"]`, `["goto"] = v` and `R["goto"] = function() end`.
---
--- A `continue` is `goto continue`, and the loop around it ends with `::continue::` on the line of its `end`
--- (or of its `until`), so that no line of the program moves.
---
--- A loop over an array (`for x in xs do`, or over a call of the global `ipairs`) is a numeric `for` that ends at the
--- first nil, in a `do` block that holds the array: it calls no iterator for an element.
---
--- A `match` is plain Lua: its value is held in a local of a `do` block, and
--- each arm is an `if` on the type of that value that binds the arm's name.
---
--- * A `class` is its method table, which is also the metatable of its values: `local C = {}; C.__index = C`
---   on the line of the `class`, then each method as `function C.name(self, ...)` on its line. A method named
---   `__close`, `__gc`, `__tostring`, `__lt` or `__le` is the metamethod of that name. The values are made by the reserved form of the
---   patched parser ([`patch/lua/`]), which reads it only in a load of [`internal.cosmic.compiled`]: `{ ... } @ C`
---   is the table the constructor makes with `C` as its metatable, and `@v == C` is the test `v is C`, `@v` being
---   the metatable of `v`. Which table literals make a value of a class is the checker's to say ([`lang.check`]'s
---   [`Checked.literals`]), so the caller names them ([`Codegen.Inputs`]'s `classes`); any other literal is a plain
---   table.
---
--- What the tree holds and Lua cannot yet say is refused with an [`Error`], and the text then lacks it: a `class`
--- declared inside another type (`class_nested_refused`), which has no table of its own at run time.
---
--- [`generate`] needs the names the scope builder ([`lang.scopes`]) resolved:
--- a `local record R` is written as `local R = {}` only where `R` is read
--- as a value, and an `is` of a local enum or alias writes the Lua type it
--- stands for. It reads nothing of other modules itself: what an `is` of an
--- imported type tests is what the caller passes ([`Codegen.Inputs`]'s `enums`,
--- `kinds` and `tags`), and without them it is a test for a table.
---
--- The generator keeps its state in a table of its own, so it is not
--- re-entrant: it runs one generation at a time, as the one thread of a cosmic
--- program does.

-- The reserved forms are read only by a load through [`internal.cosmic.compiled`]: the `load` a program or a chunk of
-- text calls refuses them ("'@' is read only in the Lua the compiler writes"), since `@v` reads a metatable whatever its
-- `__metatable` says.
--
-- TODO: reach the table of a class of another module, for a class literal or an `is` of it there, once the checker
-- has a use for one ([`lang.check`]'s `class_scope` refuses both): the table is the module's own local.
--
local type BoundaryChecks = require("lang.boundary_checks")
local type Check = require("lang.check")
local type Declarations = require("lang.declarations")
local type Types = require("lang.types")
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Scopes = require("lang.scopes")
local SyntaxCodes = require("lang.syntax_codes")
local Truthy = require("lang.truthy")

local record Codegen
  --- What a refusal is, so that a reader does not parse its `msg`: one of [`SyntaxCodes.GeneratorCode`], whose rows say the
  --- rule, why it holds and the fix.
  type Code = SyntaxCodes.GeneratorCode

  --- Something the tree holds that this generator does not write yet. `y` and `x` place its first token.
  record Error
    code: Code
    --- What is refused, in one line.
    msg: string
    --- How to write the program so that it is not refused.
    fix: string
    y: integer
    x: integer
  end

  --- What [`generate`] returns.
  record Generated
    --- The Lua. A refused construct is missing from it.
    text: string
    --- Every refusal, in source order.
    errors: {Error}
  end

  --- What the generator is told of a program beyond its syntax. A field left out tells it nothing: the Lua is then
  --- written by the syntax alone. A map is by the id of a node.
  record Inputs
    --- Whether an expression can be neither false nor nil. An `if` expression whose values all are is `c and a or b`, and
    --- any other is a function called on the spot, which is right for a value that is false or nil. By default only what
    --- the syntax shows is truthy ([`Truthy.never_false`]).
    mut truthy?: function(e: Ast.Exp): boolean
    --- The name of the class each table literal makes a value of, by the literal: the names of [`Check.Checked`]'s `literals`.
    mut classes?: {integer: string}
    --- The values of the enum a type node stands for, by the type node. `v is E` is then a test of membership, `(v == "a" or
    --- v == "b")`, not for the kind (`type(v) == "string"`): a string is no member of an enum for being a string, and a
    --- program that is told otherwise is wrong.
    mut enums?: {integer: {string}}
    --- The arguments after its value of a call of `__fact` that wraps an expression, by the expression: `__fact(v,
    --- <arguments>)`, which a run that checks what [`lang.check`] concluded of a read defines. A chunk with any begins with a
    --- definition of it that returns `v`, where none is (a process that installed no hook, a module loaded before the
    --- worker installs its own), as `(__cosmic_tc or select)` returns it; a call that begins a line is no call of the line
    --- above.
    mut wraps?: {integer: string}
    --- What [`lang.check`] resolved a type name to, by the name: `integer`, `number`, `string`, `boolean`, `function`,
    --- `true`, `false` or `nil`. A test `v is T` of a name of another module, whose declaration this generator cannot see, is
    --- then a test for that, where without it the name is a table.
    mut kinds?: {integer: string}
    --- Whether the Lua is for a build that serves every module: it drops every `local type` import that the file does not
    --- read or write as a value. A file compiled alone drops only the imports it uses as a type and keeps the `require` of
    --- the rest.
    mut served?: boolean
    --- The statement that checks the parameters of a function ([`lang.boundary_checks`]), by the function (an [`Ast.Fn`],
    --- or a class's [`Ast.Method`]). It is written on the line of the `)` that ends the parameters, after it, so that no
    --- line of the program moves and the body is as written: nothing wraps a `return`, and a tail call stays one.
    mut checks?: {integer: string}
    --- The fields the spread that begins a table literal copies, in the order the record declares them, by the literal
    --- ([`Check.Checked`]'s `spreads`): the literal is then a table of the fields of the spread's name, or where the spread is
    --- no name a function called on the spot with its value and the other items' values. Each is evaluated once and in
    --- the order written.
    mut spreads?: {integer: {string}}
    --- How `v is R` tests a record by its tag, by the tested type's node ([`Check.Checked`]'s `tags`).
    mut tags?: {integer: {string}}
    --- Each `for x in list do` that loops over the values of an array ([`Check.Checked`]'s `lists`), which is written as the
    --- numeric `for` that a loop over `ipairs(list)` is.
    mut lists?: {integer: boolean}
    --- The check of the values an [`Ast.Return`] gives ([`lang.boundary_checks`]): the values up to the last one checked are
    --- bound to locals in a `do` block on the lines they are on, the statement checks them, and the `return` gives the locals
    --- and the values after them.
    mut returns?: {integer: BoundaryChecks.Bound}
    --- The statement that checks the fields an [`Ast.Assign`] writes ([`lang.boundary_checks`]): an assignment on one line
    --- binds what its targets index and then its values to `__cosmic_f1` on in a `do` block, the statement checks them, and
    --- the targets are assigned the locals. One over several lines is written as it is. By an [`Ast.Local`], the statement
    --- that checks the locals, written after it.
    mut fields?: {integer: string}
    --- The Lua that reaches the table of the record (`R`, `M.R`, `require("m")`) whose function a method call `v:m(...)`
    --- calls, by the call ([`Check.Checked`]'s `receivers`): the call is written as `R.m(v, ...)`, since a record's value holds
    --- only its fields.
    mut receivers?: {integer: string}
  end

  --- Writes `chunk`, a parse of a program that has no errors and is scoped as `scoped` ([`lang.scopes`]'s `build`), as Lua,
  --- by what `inputs` tells of it.
  generate: function(chunk: Ast.Chunk, scoped: Scopes.Scoped, inputs?: Inputs): Generated

  --- The `classes`, `enums`, `spreads`, `tags` and `lists` of a program, from what the checker found of it (`checked`) and
  --- the types its declarations were lowered to (`lowered`). The caller fills the other fields.
  inputs_of: function(checked: Check.Checked, lowered: Declarations.Lowered): Inputs

  --- `lua`, the Lua of this generator, once the layout of a `continue` is set aside: the `::continue::` that ends a
  --- loop is deleted, and a line's trailing blanks are ignored. Two texts that are equal then are the same Lua, line for
  --- line.
  compared: function(lua: string): string

  --- Every [`Code`], in the order of its rows: the codes of [`SyntaxCodes.generator`].
  codes: {Code}
end

local codes: mut {Codegen.Code} = {}
for i, r in ipairs(SyntaxCodes.generator) do
  codes[i] = r.code
end
Codegen.codes = codes

function Codegen.compared(lua: string): string
  return (lua:gsub("::continue:: ?", ""):gsub("[ \t]+\n", "\n"))
end

--- A piece of the Lua being written, with the lines of the source it spans: `y` is the line it begins on, `h` how
--- many line breaks it holds. A part is text or a piece inside it.
local record Output
  mut y: integer
  mut h: integer
  parts: mut {string | Output}
end

--- What one generation keeps. A function assigns a field of it, not a local of the module, so that every function
--- reads the one `G`.
local record State
  mut tokens: Lexer.Tokens
  mut scoped: Scopes.Scoped
  --- The indent the node being written is at, and the indents saved by the nodes written on one line.
  mut indent: integer
  mut saved: mut {integer}
  mut errors: mut {Codegen.Error}
  --- For each loop the function being written is inside, innermost last, whether a `continue` ends its pass.
  mut loops: mut {boolean}
  --- The declaration of each binding, by the id of its name, built when a test names a local type.
  mut declarations: {integer: Ast.Node}?
  --- How many `match` statements have been written, to name their temporaries apart.
  mut matches: integer
  --- The chunk's statements.
  mut body: Ast.Block?
  --- Whether an expression can be neither false nor nil.
  mut truthy: function(e: Ast.Exp): boolean
  --- The `return` that ends the body of a loop that a `continue` jumps to the end of: no label may follow a
  --- `return` in its block, so it is written `do return ... end`.
  mut guarded: Ast.Node?
  --- The name of the class each table literal makes a value of, by the id of the literal.
  mut classes: {integer: string}
  --- The values of the enum a type node stands for, by the id of the node.
  mut enums: {integer: {string}}
  --- The arguments, after the value, of the call of `__fact` that wraps the read at a node, by the id of the node.
  mut wraps: {integer: string}
  --- What the checker resolved a type name to, by the id of the name.
  mut kinds: {integer: string}
  --- Whether the build serves every module ([`Codegen.Inputs`]'s `served`).
  mut served: boolean
  --- The statement that checks the parameters of a function, by the id of its node.
  mut checks: {integer: string}
  --- The check of the values a `return` gives, by the id of its node.
  mut returns: {integer: BoundaryChecks.Bound}
  --- The statement that checks the fields an assignment writes, or the names a `local` declares, by the id of its node.
  mut fields: {integer: string}
  --- How `v is R` tests a record by its tag, by the id of the tested type's node ([`Check.Checked`]'s `tags`).
  mut tags: {integer: {string}}
  --- The names of the fields the spread of a table literal copies, by the id of the literal.
  mut spreads: {integer: {string}}
  --- The generic `for` statements that loop over the values of an array, by the id of the statement.
  mut lists: {integer: boolean}
  --- The Lua that reaches the table of the record a method call calls a function of, by the id of the call.
  mut receivers: {integer: string}
  --- What the names of the variables the generator adds around the program's own code begin with, such that none is a name
  --- of the chunk ([`Scopes.unused_name`]): `__cosmic_`, `__m` for the value of a `match`, and `__v` for the parameter that
  --- holds the value of an `is`.
  mut hidden: string
  mut held_match: string
  mut held_value: string
end

local NO_TOKENS <const>: Lexer.Tokens = Lexer.lex("", "").tokens

local G: State = {
  tokens = NO_TOKENS, scoped = { vars = {}, list = {}, resolved = {}, globals = {}, global_writes = {}, errors = {} },
  indent = 0, saved = {}, errors = {}, loops = {}, declarations = nil, matches = 0, body = nil,
  truthy = Truthy.never_false, guarded = nil, classes = {}, enums = {}, wraps = {}, kinds = {}, tags = {}, served = false,
  checks = {}, returns = {}, fields = {}, spreads = {}, lists = {}, receivers = {},
  hidden = "", held_match = "", held_value = "",
}

local base_of <const> = Ast.base

-- Output ----------------------------------------------------------------------------------------------------------

local function new(y: integer): Output
  return { y = y, h = 0, parts = {} }
end

local function put(out: Output, s: string)
  local parts = out.parts
  parts[#parts + 1] = s
end

--- Appends `s`, which may hold line breaks (a long string), and counts them.
local function put_counted(out: Output, s: string)
  put(out, s)
  -- Almost every piece is a token on one line, which a plain find tells at half the cost of a gsub.
  if s:find("\n", 1, true) ~= nil then
    local _, breaks = s:gsub("\n", "")
    out.h = out.h + breaks
  end
end

--- A piece that is `s` alone, on line `y`.
local function text(y: integer, s: string): Output
  local out = new(y)
  put_counted(out, s)
  return out
end

--- Appends `child`, if it holds anything, on the line it begins on: a line break for each line it is below
--- where `out` has got to, else `space` between them. `indent` is written before the child where it is on a line of
--- its own, or where no space is.
local function add_child(out: Output, child: Output, space?: string, indent?: integer)
  if #child.parts == 0 then
    return
  end
  if child.y ~= -1 and child.y < out.y then
    out.y = child.y
  end
  if child.y > out.y + out.h then
    local delta = child.y - (out.y + out.h)
    out.h = out.h + delta
    put(out, ("\n"):rep(delta))
  elseif space ~= nil then
    if space ~= "" then
      put(out, space)
    end
    indent = nil
  end
  if indent ~= nil then
    put(out, ("   "):rep(indent))
  end
  local parts = out.parts
  parts[#parts + 1] = child
  out.h = out.h + child.h
end

--- Puts `(` before the piece and `)` after it.
local function parenthesize(out: Output)
  table.insert(out.parts, 1, "(")
  put(out, ")")
end

--- The text of `out` and what it holds, with an explicit stack: a chain of a hundred thousand operands nests that deep.
--- The stack is two tables, the pieces around the one being read and the index of the next part of each, so that a piece
--- makes no table.
local function flatten(root: Output): string
  local pieces: mut {string} = {}
  local around: mut {integer: {string | Output}} = {}
  local places: mut {integer: integer} = {}
  local depth = 0
  local parts: {string | Output} = root.parts
  local at = 1
  while true do
    local part = parts[at]
    if part == nil then
      if depth == 0 then
        break
      end
      parts, at = assert(around[depth]), assert(places[depth])
      depth = depth - 1
    elseif part is string then
      pieces[#pieces + 1] = part
      at = at + 1
    else
      depth = depth + 1
      around[depth], places[depth] = parts, at + 1
      parts, at = part.parts, 1
    end
  end
  return table.concat(pieces)
end

-- Indent ----------------------------------------------------------------------------------------------------------

--- Called on entering a node that holds a block, `y` the line it begins on and `child_y` the line its first child
--- begins on: a child on another line is one indent deeper, and one on the same line is written with none.
local function indent_in(y: integer, child_y: integer)
  if child_y ~= y then
    local enclosing = G.saved[#G.saved]
    if G.indent == 0 and enclosing ~= nil then
      G.indent = enclosing + 1
    else
      G.indent = G.indent + 1
    end
  else
    G.saved[#G.saved + 1] = G.indent
    G.indent = 0
  end
end

local function indent_out(y: integer, child_y: integer)
  if child_y ~= y then
    G.indent = G.indent - 1
  else
    -- Each [`indent_out`] of a node whose child is on its line follows the [`indent_in`] that saved the indent.
    G.indent = assert(table.remove(G.saved), "indent_out has no indent saved by an indent_in")
  end
end

-- Places ------------------------------------------------------------------------------------------------------------

local function line_of(token: integer): integer
  return Lexer.y(G.tokens, token)
end

local function refuse(code: Codegen.Code, token: integer, msg: string, fix: string)
  table.insert(G.errors, { code = code, msg = msg, fix = fix, y = Lexer.y(G.tokens, token), x = Lexer.x(G.tokens, token) })
end

--- The words Lua 5.5 reserves, every one of which the grammar lets name a field, a key or a function of a record: the
--- Lua made indexes it with a string (`t["end"]`).
local RESERVED_FIELDS <const>: mut {string: boolean} = {}
for _, word in ipairs(Lexer.lua_words) do
  RESERVED_FIELDS[word] = true
end

-- Types -------------------------------------------------------------------------------------------------------------

local LUA_TYPES <const>: {string: string} = {
  string = "string", number = "number", integer = "number", boolean = "boolean", thread = "thread",
}

--- The declaration of each binding of the chunk that is one: found once, when a test names a local type.
local function declarations_of(chunk_body: Ast.Block): {integer: Ast.Node}
  local found: mut {integer: Ast.Node} = {}
  Ast.walk(chunk_body, function(node: Ast.Node): boolean
    if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Enum") or (node.kind == "Alias") or
        (node.kind == "Import") then
      found[node.name.id] = node
    end
    return true
  end)
  return found
end

local lua_type: function(t: Ast.Type, hops: integer): string

--- The type a declaration stands for, as a test of a value of it writes it.
local function declared_type(declaration: Ast.Node, hops: integer): string -- checked: not_assigned
  if (declaration.kind == "Enum") then
    return if declaration.numeric == true then "number" else "string" end
  elseif (declaration.kind == "Alias") then
    if hops > 0 then
      return lua_type(declaration.type, hops - 1)
    end
  end
  return "table"
end

--- The member of the type `holder` that is called `name`, if it declares a type of that name.
local function nested_type(holder: Ast.Node, name: string): Ast.Node?
  if (holder.kind == "Record") or (holder.kind == "Interface") or (holder.kind == "Class") then
    for _, m in ipairs(holder.members) do
      if ((m.kind == "Record") or (m.kind == "Interface") or (m.kind == "Class") or (m.kind == "Enum") or (m.kind == "Alias")) and
          m.name.name == name then
        return m
      end
    end
  end
  return nil
end

--- The declaration the type name `t` names, found through the bindings the scope builder resolved and the
--- nested types of records; nil where it names none of this file's (a primitive, a global, a type of another module).
--- `resolved` tells whether the head of the name is a binding at all.
local function declaration_of(t: Ast.TypeName): Ast.Node?, boolean
  local path = t.path
  local var_id = G.scoped.resolved[t.id]
  if var_id == nil then
    return nil, false
  end
  local held = G.declarations
  local body = G.body
  if held == nil and body ~= nil then
    held = declarations_of(body)
    G.declarations = held
  end
  local declaration: Ast.Node? = nil
  if held ~= nil then
    -- `resolved` holds only the ids of `vars`.
    local var = assert(G.scoped.vars[var_id], "the scope builder resolved a name to a binding it does not hold")
    declaration = held[var.id]
  end
  for i, name in ipairs(path) do
    if i > 1 then
      if declaration == nil then
        break
      end
      declaration = nested_type(declaration, name)
    end
  end
  return declaration, true
end

--- The Lua type a value of `t` has: what `type(v)` returns for it. A type this file does not
--- resolve (one of another module) is a table. `hops` bounds the aliases followed.
lua_type = function(t: Ast.Type, hops: integer): string
  if (t.kind == "TypeName") then
    local declaration, resolved = declaration_of(t)
    if not resolved then
      return #t.path == 1 and LUA_TYPES[assert(t.path[1])] or "table" -- checked: and_ternary
    end
    if declaration == nil then
      return "table"
    end
    return declared_type(declaration, hops)
  elseif t.kind == "TypeFunction" then
    return "function"
  elseif t.kind == "TypeNil" then
    return "nil"
  elseif t.kind == "TypeString" then
    return "string"
  elseif (t.kind == "TypeMut") then
    return lua_type(t.inner, hops)
  end
  return "table"
end

local union_members: function(t: Ast.Type, hops: integer): {Ast.Type}?

--- Appends `t` to `out`, or its members where it is a union.
local function append_members(out: mut {Ast.Type}, t: Ast.Type, hops: integer) -- checked: not_assigned
  local members = union_members(t, hops)
  if members == nil then
    out[#out + 1] = t
  else
    table.move(members, 1, #members, #out + 1, out)
  end
end

--- The types a union stands for, which `t` is where it is written as an alias of one (a program cannot write the
--- union in a test, which has one type): a value of a union is tested for each member in turn. Nil where `t` is
--- no union.
union_members = function(t: Ast.Type, hops: integer): {Ast.Type}?
  local out: mut {Ast.Type} = {}
  if (t.kind == "TypeUnion") then
    for _, member in ipairs(t.members) do
      append_members(out, member, hops)
    end
    return out
  elseif (t.kind == "TypeOptional") then
    append_members(out, t.inner, hops)
    local missing: Ast.TypeNil = { kind = "TypeNil", id = 0, first = t.last, last = t.last }
    out[#out + 1] = missing
    return out
  elseif (t.kind == "TypeName") and hops > 0 then
    local declaration = declaration_of(t)
    if declaration ~= nil and (declaration.kind == "Alias") then
      return union_members(declaration.type, hops - 1)
    end
  end
  return nil
end

--- `t`, or the type it is an alias of where it names a local alias, however many hops: the type a test is for.
local function through_aliases(t: Ast.Type, hops: integer): Ast.Type
  local cur = t
  while hops > 0 and (cur.kind == "TypeName") do
    local declaration = declaration_of(cur)
    if declaration ~= nil and (declaration.kind == "Alias") then
      cur = declaration.type
      hops = hops - 1
    else
      break
    end
  end
  return cur
end

-- Expressions -----------------------------------------------------------------------------------------------------

local AND_PRECEDENCE <const> = 2
local PRECEDENCE <const>: {string: integer} = {
  ["or"] = 1, ["and"] = AND_PRECEDENCE, ["<"] = 3, [">"] = 3, ["<="] = 3, [">="] = 3, ["~="] = 3, ["=="] = 3, ["|"] = 4,
  ["~"] = 5, ["&"] = 6, ["<<"] = 7, [">>"] = 7, [".."] = 8, ["+"] = 9, ["-"] = 9, ["*"] = 10, ["/"] = 10,
  ["//"] = 10, ["%"] = 10, ["^"] = 12,
}
local UNARY_PRECEDENCE <const> = 11
local IS_PRECEDENCE <const> = 3
local CAST_PRECEDENCE <const> = 50
local POSTFIX_PRECEDENCE <const> = 100

--- Whether every value of the `if` expression `node` but its `else` is truthy, so that it is `c and a or b`.
local function all_truthy(node: Ast.IfExp): boolean
  for _, arm in ipairs(node.arms) do
    if not G.truthy(arm.value) then
      return false
    end
  end
  return true
end

--- The precedence of the operator an expression ends in, or nil where it is not one (a name, a parenthesis, a table):
--- an operand of a higher precedence than the operator it stands under is written in parentheses.
local function precedence(e: Ast.Exp): integer?
  if (e.kind == "Binary") then
    return PRECEDENCE[e.op]
  elseif e.kind == "Unary" then
    return UNARY_PRECEDENCE
  elseif (e.kind == "IsTest") then
    if union_members(e.type, 32) ~= nil then
      -- A test for each member, or a function called on the spot where the value is no name.
      local value = e.value
      return (value.kind == "Name") and PRECEDENCE["or"] or nil -- checked: and_ternary
    end
    return IS_PRECEDENCE
  elseif e.kind == "Cast" then
    return CAST_PRECEDENCE
  elseif e.kind == "Call" or e.kind == "MethodCall" or e.kind == "Field" or e.kind == "Index" then
    return POSTFIX_PRECEDENCE
  elseif (e.kind == "IfExp") then
    -- A function called on the spot is a primary expression.
    return if all_truthy(e) then PRECEDENCE["or"] else nil end
  end
  return nil
end

--- The expression that `e` is written to the left of, or nil where it has none.
local function left_of(e: Ast.Exp): Ast.Exp?
  if (e.kind == "Binary") then
    return e.left
  elseif (e.kind == "Call") then
    return e.callee
  elseif (e.kind == "Field") then
    return e.object
  elseif (e.kind == "Index") then
    return e.object
  elseif (e.kind == "MethodCall") then
    return e.object
  elseif (e.kind == "IsTest") then
    return e.value
  elseif (e.kind == "Cast") then
    return e.value
  end
  return nil
end

--- Whether the expression begins with a long string, which an index brackets with spaces: `t[ [[k]] ]`.
local function begins_long(e: Ast.Exp): boolean
  local cur = e
  while true do
    local nxt = left_of(cur)
    if nxt == nil then
      break
    end
    cur = nxt
  end
  return (cur.kind == "String") and cur.long
end

local exp: function(e: Ast.Exp): Output
local block: function(b: Ast.Block): Output

--- The items of a list written with `,` between them, the list beginning on line `y`: the arguments of a call and
--- the values of a statement.
local function list(y: integer, items: {Output}): Output
  local out = new(y)
  local space: string? = nil
  for i, child in ipairs(items) do
    if i > 1 then
      put(out, ",")
      space = " "
    end
    add_child(out, child, space, child.y ~= y and G.indent or nil) -- checked: and_ternary
  end
  return out
end

local function exps(values: {Ast.Exp}, y: integer): Output -- checked: not_assigned
  local outs: mut {Output} = {}
  for i, value in ipairs(values) do
    outs[i] = exp(value)
  end
  return list(y, outs)
end

--- The number's text, without its digit separators.
local function number_text(token: integer): string
  local word = assert(G.tokens.text[token], "a number token the lexer did not make")
  return (word:gsub("_", ""))
end

--- The parameters of a function, as the `(`...`)` at token `open` has them.
local function params_of(open: integer, params: {Ast.Param}): Output
  local outs: mut {Output} = {}
  for i, p in ipairs(params) do
    local name = p.name
    outs[i] = text(line_of(p.first), name ~= nil and name.name or "...") -- checked: and_ternary
  end
  return list(line_of(open), outs)
end

--- The fields of a table literal.
local function item(it: Ast.Item): Output
  local y = line_of(it.first)
  local out = new(y)
  if (it.kind == "Named") then
    add_child(out, text(y, if RESERVED_FIELDS[it.name] == true then "[\"" .. it.name .. "\"]" else it.name end))
    put(out, " = ")
    add_child(out, exp(it.value))
  elseif (it.kind == "Keyed") then
    put(out, "[")
    local key = exp(it.key)
    if begins_long(it.key) then
      table.insert(key.parts, 1, " ")
      put(key, " ")
    end
    add_child(out, key)
    put(out, "] = ")
    add_child(out, exp(it.value))
  elseif (it.kind == "Positional") then
    add_child(out, exp(it.value))
  end
  return out
end

local LUA_WORDS <const>: {string: boolean} = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true, ["end"] = true, ["false"] = true,
  ["for"] = true, ["function"] = true, ["goto"] = true, ["global"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
  ["nil"] = true, ["not"] = true, ["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

--- The name of a field in a table constructor (`key`) and in an index of `s` (`.key` or `["key"]`), as Lua spells it.
local function field_spelling(name: string): string, string
  if name:match("^[%a_][%w_]*$") ~= nil and LUA_WORDS[name] ~= true then
    return name, "." .. name
  end
  local quoted = string.format("%q", name)
  return "[" .. quoted .. "]", "[" .. quoted .. "]"
end

--- The name an item of a literal of a record gives a field: `name = v` or `["name"] = v`.
local function given_name(it: Ast.Item): string?
  if (it.kind == "Named") then
    return it.name
  elseif (it.kind == "Keyed") then
    local key = Ast.peel(it.key)
    if (key.kind == "String") then
      return key.value
    end
  end
  return nil
end

--- A literal `{ ...source, a = 1 }` whose source is a name: one constructor, `{ b = source.b, a = 1 }`. The items of a
--- constructor are evaluated in the order written, so the fields are copied before any value after the spread runs, and a
--- name may be read for each of them. A field an item after the spread gives is not copied.
local function named_spread(node: Ast.Table, source: Ast.Exp, copied: {string}): Output
  local y = line_of(node.first)
  local yend = line_of(node.last)
  local given: mut {string: boolean} = {}
  for _, it in ipairs(node.items) do
    local name = given_name(it)
    if name ~= nil then
      given[name] = true
    end
  end
  local source_y = line_of(source.first)
  local out = new(y)
  indent_in(y, source_y)
  put(out, "{")
  local written = 0
  for _, name in ipairs(copied) do
    if given[name] ~= true then
      written = written + 1
      if written > 1 then
        put(out, ",")
      end
      local key, read = field_spelling(name)
      local copy = new(source_y)
      put(copy, key .. " = ")
      add_child(copy, exp(source))
      put(copy, read)
      add_child(out, copy, " ", if source_y ~= y then G.indent else nil end)
    end
  end
  for i, it in ipairs(node.items) do
    if i > 1 then
      if written > 0 or i > 2 then
        put(out, ",")
      end
      local child = item(it)
      add_child(out, child, " ", if child.y ~= y then G.indent else nil end)
    end
  end
  indent_out(y, source_y)
  add_child(out, text(yend, "}"), " ", G.indent)
  return out
end

--- A literal `{ ...source, a = 1 }` whose source is no name: the copy is made first by a function called on the spot, and
--- a second one sets the fields after the spread into the copy:
--- `(function(c, v1) c.a = v1 return c end)((function(s) return { a = s.a, b = s.b } end)(source), 1)`.
--- The arguments are evaluated in the order written, so the source is evaluated once and is copied before any value after
--- it runs (a value that changes the source does not change the copy), and those values are evaluated where they are
--- written, with the varargs of the function around them. The copy names the fields the record declares (`fields`),
--- and not what the source table holds. Assigning a field of the fresh copy is no write to a fixed field: the checker has
--- passed the literal.
local function spread_literal(node: Ast.Table, spread: Ast.Spread, fields: {string}): Output
  local y = line_of(node.first)
  local yend = line_of(node.last)
  local items = node.items
  local params: mut {string} = { "c" }
  local sets: mut {string} = {}
  for i, it in ipairs(items) do
    if i > 1 then
      local name = given_name(it)
      local param = "v" .. tostring(i - 1)
      params[#params + 1] = param
      if name ~= nil then
        local _, at = field_spelling(name)
        sets[#sets + 1] = "c" .. at .. " = " .. param
      end
    end
  end
  local copies: mut {string} = {}
  for i, name in ipairs(fields) do
    local key, read = field_spelling(name)
    copies[i] = key .. " = s" .. read
  end
  local copy = "(function(s) return { " .. table.concat(copies, ", ") .. " } end)("
  local out = new(y)
  if #sets == 0 then
    put(out, copy)
  else
    put(out, "(function(" .. table.concat(params, ", ") .. ") " .. table.concat(sets, " ") .. " return c end)(" .. copy)
  end
  local child_y = line_of(spread.first)
  indent_in(y, child_y)
  add_child(out, exp(spread.value))
  put(out, ")")
  for i, it in ipairs(items) do
    if i > 1 then
      put(out, ",")
      local child = exp(it.value)
      add_child(out, child, " ", if child.y ~= y then G.indent else nil end)
    end
  end
  indent_out(y, child_y)
  add_child(out, text(yend, if #sets == 0 then "" else ")" end), "", G.indent)
  return out
end

local function table_literal(node: Ast.Table): Output
  local y = line_of(node.first)
  local yend = line_of(node.last)
  local items = node.items
  local spread = items[1]
  if spread ~= nil and (spread.kind == "Spread") then
    local fields = G.spreads[node.id]
    if fields == nil then
      error("lang.codegen: a table literal has a spread that the checker did not resolve (generate takes `spreads`)")
    end
    local source = Ast.peel(spread.value)
    if source.kind == "Name" and G.wraps[source.id] == nil then
      return named_spread(node, source, fields)
    end
    return spread_literal(node, spread, fields)
  end
  local out = new(y)
  local class = G.classes[node.id]
  local made = if class ~= nil then " @ " .. class else "" end
  if #items == 0 then
    put(out, "{}" .. made)
    return out
  end
  local child_y = line_of(items[1].first)
  indent_in(y, child_y)
  put(out, "{")
  local children: mut {Output} = {}
  for i, it in ipairs(items) do
    children[i] = item(it)
  end
  for i, child in ipairs(children) do
    add_child(out, child, " ", child.y ~= y and G.indent or nil) -- checked: and_ternary
    if i < #children or yend ~= y then
      put(out, ",")
    end
  end
  indent_out(y, child_y)
  add_child(out, text(yend, "}" .. made), " ", G.indent)
  return out
end

--- A function's parameters and body after its `function` token or name: `head` has been written, and the text
--- before the parameters is `(`.
local function function_rest(out: Output, y: integer, fn: Ast.Fn) -- checked: not_assigned
  local body = fn.body
  local body_y = line_of(body.first)
  add_child(out, params_of(fn.first, fn.params))
  put(out, ")")
  local check = G.checks[fn.id]
  if check ~= nil then
    put(out, " " .. check)
  end
  add_child(out, block(body), " ")
  indent_out(y, body_y)
  add_child(out, text(line_of(body.close), "end"), " ", G.indent)
end

local function function_literal(node: Ast.FunctionLit): Output
  local y = line_of(node.first)
  local fn = node.fn
  local outer = G.loops
  G.loops = {}
  indent_in(y, line_of(fn.body.first))
  local out = new(y)
  put(out, "function(")
  function_rest(out, y, fn)
  G.loops = outer
  return out
end

--- Wraps `child` in parentheses where an operator of precedence `own` stands over an operand that binds looser.
local function guard(own: integer, operand: Ast.Exp, child: Output)
  local inner = precedence(operand)
  -- `a == type(b) == "string"` is not `a == (b is string)`.
  if inner ~= nil and (own > inner or (own == IS_PRECEDENCE and inner == IS_PRECEDENCE and (operand.kind == "IsTest"))) then
    parenthesize(child)
  end
end

--- The class a type names, through the aliases of the file, or nil where it names none of this file's.
local function class_named(t: Ast.Type): Ast.Class?
  if (t.kind == "TypeName") then
    local declaration = declaration_of(t)
    if declaration ~= nil and (declaration.kind == "Class") then
      return declaration
    end
  end
  return nil
end

--- The values of the enum the tested type `declared` stands for, or nil where it is none.
local function enum_values_of(declared: Ast.Type): {string}?
  return G.enums[base_of(through_aliases(declared, 32)).id]
end

--- Appends to `out` the test that `read` of a value is one of `literals`, each a string of Lua: `v == "a"`, or
--- `(v == "a" or v == "b")`. The value is a name, so it is read for each: `first` is the first read, and `again` writes
--- the others.
local function one_of(out: Output, first: Output, again: function(): Output, read: string, literals: {string})
  if #literals == 0 then
    -- No value is a member of an enum without one: false whatever the read gives, which a checked run may check.
    put(out, "(")
    add_child(out, first, "", G.indent)
    put(out, read .. " == nil and false)")
    return
  end
  if #literals > 1 then
    put(out, "(")
  end
  for i, literal in ipairs(literals) do
    if i > 1 then
      put(out, " or ")
    end
    add_child(out, if i == 1 then first else again() end, "", G.indent)
    put(out, read .. " == " .. literal)
  end
  if #literals > 1 then
    put(out, ")")
  end
end

--- The test of `value` for the type `t`, on the line `y`: one of three shapes, for what `t`
--- stands for through its aliases, or for a class the test of its metatable: `@v == C`. `operand` is the
--- expression `value` writes, which a prefix operator takes in parentheses where it binds looser.
local function type_test(declared: Ast.Type, value: Output, y: integer, operand?: Ast.Exp, held?: string): Output
  local t = through_aliases(declared, 32)
  local out = new(y)
  --- The value read again, as a name or as the parameter that holds it. A checked run checks its first read alone.
  local function again(): Output
    if operand ~= nil and operand.kind == "Name" then
      return text(line_of(operand.first), operand.text)
    end
    return text(y, held or G.held_value)
  end
  local tag = G.tags[declared.id]
  if tag ~= nil then
    -- A record the value may be is a table, and the one its tag names, or the one with a field only it has, where
    -- the value may be another.
    local field = tag[1] or ""
    -- Only a test of a field after the table test needs the parentheses. The plain table test is written as the test
    -- of a type with no tag is, so the Lua is the same whether or not the compile was given the declarations that tag
    -- it: the boot compiles the seed with none ([`core/bridge.lua`]), and `cosmic compile` with the binary's.
    put(out, if field ~= "" then "(type(" else "type(" end)
    add_child(out, value, "", G.indent)
    put(out, ") == \"table\"")
    if field ~= "" then
      local members: mut {string} = {}
      for i, member in ipairs(tag) do
        if i > 1 then
          members[#members + 1] = Lexer.lua_string(member)
        end
      end
      local read = if RESERVED_FIELDS[field] == true then "[\"" .. field .. "\"]" else "." .. field end
      put(out, " and ")
      if #members == 0 then
        -- A field the record alone has, which a value of another never holds.
        add_child(out, again(), "", G.indent)
        put(out, read .. " ~= nil")
      else
        one_of(out, again(), again, read, members)
      end
    end
    if field ~= "" then put(out, ")") end
    return out
  end
  local class = class_named(t)
  local resolved = G.kinds[base_of(t).id]
  local enum_values = enum_values_of(t)
  if class ~= nil then
    if operand ~= nil then
      guard(UNARY_PRECEDENCE, operand, value)
    end
    put(out, "@")
    add_child(out, value, "", G.indent)
    put(out, " == " .. class.name.name)
  elseif (t.kind == "TypeName") and #t.path == 1 and t.path[1] == "integer" then
    put(out, "math.type(")
    add_child(out, value, "", G.indent)
    put(out, ") == \"integer\"")
  elseif enum_values ~= nil then
    -- A string that is the type's kind is no member of an enum: the test is for the values.
    local members: mut {string} = {}
    for i, v in ipairs(enum_values) do
      members[i] = Lexer.lua_string(v)
    end
    one_of(out, value, again, "", members)
  elseif resolved == "integer" then
    put(out, "math.type(")
    add_child(out, value, "", G.indent)
    put(out, ") == \"integer\"")
  elseif t.kind == "TypeNil" or resolved == "nil" then
    add_child(out, value, "", G.indent)
    put(out, " == nil")
  elseif resolved == "true" or resolved == "false" then
    add_child(out, value, "", G.indent)
    if resolved == "true" then
      put(out, " == true")
    else
      put(out, " == false")
    end
  elseif (t.kind == "TypeBool") then
    add_child(out, value, "", G.indent)
    put(out, if t.value then " == true" else " == false" end)
  elseif (t.kind == "TypeString") then
    add_child(out, value, "", G.indent)
    put(out, " == " .. Lexer.lua_string(t.value))
  else
    put(out, "type(")
    add_child(out, value, "", G.indent)
    -- The line must not break inside the quotes where the type is on a later line than the test, which is no Lua.
    local word = resolved
    if word == nil then
      word = lua_type(t, 32)
    end
    put(out, ") == \"" .. word .. "\"")
  end
  return out
end

--- A test `v is T`. Where `T` is a union (through an alias), it is a test for each member, joined by `or`, for
--- a name; any other value is held in the parameter of a function called on the spot, so that it
--- is evaluated once.
local function is_test(node: Ast.IsTest, value: Output): Output
  local value_node = node.value
  local members = union_members(node.type, 32)
  local tag = G.tags[node.type.id]
  local rereads = (tag ~= nil and (tag[1] or "") ~= "") or enum_values_of(node.type) ~= nil
  if members == nil and rereads and not ((value_node.kind == "Name")) then
    -- The test of a tag field or for an enum reads the value more than once: it is held in the parameter of a function called on the spot.
    local held_out = new(line_of(node.value.last + 1))
    put(held_out, "(function(" .. G.held_value .. ") return ")
    add_child(held_out, type_test(node.type, text(value.y, G.held_value), value.y), "", G.indent)
    put(held_out, " end)(")
    add_child(held_out, value, "", G.indent)
    put(held_out, ")")
    return held_out
  elseif members == nil then
    return type_test(node.type, value, line_of(node.value.last + 1), node.value)
  end
  local y = value.y
  local out = new(line_of(node.value.last + 1))
  local held = not ((value_node.kind == "Name"))
  if held then
    put(out, "(function(" .. G.held_value .. ") return ")
  end
  for i, member in ipairs(members) do
    if i > 1 then
      put(out, " or ")
    end
    local operand: Output
    if held then
      operand = text(y, G.held_value)
    elseif i == 1 then
      operand = value
    else
      operand = exp(node.value)
    end
    add_child(out, type_test(member, operand, y, not held and node.value or nil), "", G.indent) -- checked: and_ternary
  end
  if held then
    put(out, " end)(")
    add_child(out, value, "", G.indent)
    put(out, ")")
  end
  return out
end

--- `e` given the output `left` of the expression to its left, the one [`left_of`] finds. The pieces of `e` are all
--- written before the indent is read: a node is written after its children.
local function combine(e: Ast.Exp, left: Output): Output
  if (e.kind == "Binary") then
    local op = e.op
    -- `PRECEDENCE` holds every operator of [`Ast.BinaryOp`].
    local own = assert(PRECEDENCE[op], "a binary operator without a precedence")
    local out = new(line_of(e.left.last + 1))
    local right = exp(e.right)
    guard(own, e.left, left)
    guard(own, e.right, right)
    add_child(out, left, "", G.indent)
    put(out, " ")
    put(out, op)
    add_child(out, right, " ", G.indent)
    return out
  elseif (e.kind == "Field") then
    local out = new(line_of(e.object.last + 1))
    add_child(out, left, "", G.indent)
    if RESERVED_FIELDS[e.name] == true then
      add_child(out, text(line_of(e.last), "[\"" .. e.name .. "\"]"), "", G.indent)
    else
      put(out, ".")
      add_child(out, text(line_of(e.last), e.name), "", G.indent)
    end
    return out
  elseif (e.kind == "Index") then
    local out = new(line_of(e.object.last + 1))
    local key = exp(e.key)
    if begins_long(e.key) then
      table.insert(key.parts, 1, " ")
      put(key, " ")
    end
    add_child(out, left, "", G.indent)
    put(out, "[")
    add_child(out, key, "", G.indent)
    put(out, "]")
    return out
  elseif (e.kind == "Call") then
    local y = line_of(e.callee.last + 1)
    local out = new(y)
    local args = exps(e.args, y)
    add_child(out, left, "", G.indent)
    put(out, "(")
    add_child(out, args, "", G.indent)
    put(out, ")")
    return out
  elseif (e.kind == "MethodCall") then
    local colon = e.object.last + 1
    local y = line_of(colon + 2)
    local table_of = G.receivers[e.id]
    if table_of ~= nil then
      -- A function of a record, which its value does not hold: called on the record's table, with the value first.
      local read = if RESERVED_FIELDS[e.name] == true then "[\"" .. e.name .. "\"]" else "." .. e.name end
      local out = new(line_of(e.object.first))
      put(out, table_of .. read .. "(")
      local object = e.object
      -- A call gives its first value alone as the receiver, as `f():m()` does: in parentheses, it gives no more.
      local several = object.kind == "Call" or object.kind == "MethodCall" or object.kind == "Vararg"
      if several then put(out, "(") end
      add_child(out, left, "", G.indent)
      if several then put(out, ")") end
      if #e.args > 0 then
        put(out, ",")
        add_child(out, exps(e.args, y), " ", G.indent)
      end
      put(out, ")")
      return out
    end
    local method = new(line_of(colon))
    add_child(method, left, "", G.indent)
    put(method, ":")
    add_child(method, text(line_of(colon + 1), e.name), "", G.indent)
    local out = new(y)
    local args = exps(e.args, y)
    add_child(out, method, "", G.indent)
    put(out, "(")
    add_child(out, args, "", G.indent)
    put(out, ")")
    return out
  elseif (e.kind == "IsTest") then
    return is_test(e, left)
  elseif (e.kind == "Cast") then
    local out = new(line_of(e.value.last + 1))
    add_child(out, left, "", G.indent)
    return out
  end
  return new(1)
end

--- Whether `node` or a node under it, apart from those of a function inside, is a `...`.
local function holds_vararg(node: Ast.Node): boolean
  return Ast.any(node, function(cur: Ast.Node): boolean
    return cur.kind == "Vararg"
  end, function(cur: Ast.Node): boolean
    return cur.kind ~= "FunctionLit"
  end)
end

--- An arm of an `if` expression with the Lua written for its condition and its value.
local record WrittenArm
  arm: Ast.ExpArm
  cond: Output
  value: Output
end

--- An `if` expression whose values all are truthy as the `c and a or b` it stands for: each arm's `then` is the
--- `and` and each `elseif` and the `else` an `or`, at the lines the keywords are on. Any other is a function called
--- on the spot, since `c and a or b` is `b` when `a` is false or nil, and the function keeps each value to one.
--- A statement that [`hoisted_if`] can write has no function: only where the `if` expression is its one value.
local function if_expression(node: Ast.IfExp): Output
  -- TODO: write an `if` expression in a call argument, a field or an index as an `if` statement too, once codegen can
  -- tell that what comes before it in the statement is not changed by the arms (a purity analysis it does not have).
  local arms = node.arms
  local plain = all_truthy(node)
  local written: mut {WrittenArm} = {}
  for _, arm in ipairs(arms) do
    local cond = exp(arm.cond)
    local value = exp(arm.value)
    if plain then
      guard(AND_PRECEDENCE, arm.cond, cond)
      guard(AND_PRECEDENCE, arm.value, value)
    end
    written[#written + 1] = { arm = arm, cond = cond, value = value }
  end
  local rest = exp(node.else_value)
  if not plain then
    local varargs = holds_vararg(node)
    local out = new(line_of(node.first))
    put(out, if varargs then "(function(...)" else "(function()" end)
    for i, w in ipairs(written) do
      local arm = w.arm
      add_child(out, text(line_of(arm.first - 1), if i == 1 then "if" else "elseif" end), " ", G.indent)
      add_child(out, w.cond, " ", G.indent)
      add_child(out, text(line_of(arm.value.first - 1), "then return ("), " ", G.indent)
      add_child(out, w.value, "", G.indent)
      put(out, ")")
    end
    add_child(out, text(line_of(node.else_value.first - 1), "else return ("), " ", G.indent)
    add_child(out, rest, "", G.indent)
    put(out, ")")
    add_child(out, text(line_of(node.last), if varargs then "end end)(...)" else "end end)()" end), " ", G.indent)
    return out
  end
  local acc: Output? = nil
  for _, w in ipairs(written) do
    local arm = w.arm
    local both = new(line_of(arm.value.first - 1))
    add_child(both, w.cond, "", G.indent)
    put(both, " and")
    add_child(both, w.value, " ", G.indent)
    if acc == nil then
      acc = both
    else
      local joined = new(line_of(arm.first - 1))
      add_child(joined, acc, "", G.indent)
      put(joined, " or")
      add_child(joined, both, " ", G.indent)
      acc = joined
    end
  end
  local out = new(line_of(node.else_value.first - 1))
  if acc ~= nil then
    add_child(out, acc, "", G.indent)
  end
  put(out, " or")
  add_child(out, rest, " ", G.indent)
  return out
end

--- The `if` expression `value` where it is one that is not `c and a or b`, else nil: the one a statement can write as
--- an `if` statement.
local function hoistable(value: Ast.Exp): Ast.IfExp?
  -- A parenthesis around an `if` expression only makes it one value, which it is.
  local cur = Ast.peel(value)
  if cur.kind == "IfExp" and not all_truthy(cur) then
    return cur
  end
  return nil
end

--- Whether a name `name` is read or written anywhere under `node`, a function inside included. A rough test: it ignores
--- shadowing, so it errs toward a name being there.
local function mentions(node: Ast.Node, name: string): boolean
  return Ast.any(node, function(cur: Ast.Node): boolean
    return cur.kind == "Name" and cur.text == name
  end)
end

--- The `if` expression `node` as the `if` statement it stands for, which does with the value of the arm that is taken what
--- `head` and `tail` say around it (`x = ` and nothing, or `return (` and `)`): there is no function to create and call.
--- Only the taken arm is evaluated, and the value is one (`tail`'s parenthesis cuts a call or a `...` to one in a `return`,
--- and an assignment to a single name takes one). An arm that is an `if` expression of this kind is a nested `if`
--- statement. Each keyword is at the line it is on in the source.
local function hoisted_if(node: Ast.IfExp, head: string, tail: string): Output
  local out = new(line_of(node.first))
  --- Appends `child`: after a space, or with nothing before it where it is the first piece of the statement.
  local function piece(child: Output)
    local space = if #out.parts == 0 then "" else " " end
    add_child(out, child, space, G.indent)
  end
  --- The value `value` as the arm's body, after the keyword text `word` that is at line `y`.
  local function arm_body(y: integer, word: string, value: Ast.Exp)
    local nested = hoistable(value)
    if nested ~= nil then
      piece(text(y, word))
      piece(hoisted_if(nested, head, tail))
    else
      piece(text(y, word .. " " .. head))
      add_child(out, exp(value), "", G.indent)
      put(out, tail)
    end
  end
  for i, arm in ipairs(node.arms) do
    piece(text(line_of(arm.first - 1), if i == 1 then "if" else "elseif" end))
    piece(exp(arm.cond))
    arm_body(line_of(arm.value.first - 1), "then", arm.value)
  end
  arm_body(line_of(node.else_value.first - 1), "else", node.else_value)
  piece(text(line_of(node.last), "end"))
  return out
end

--- The `return` `s`, whose values up to `returned.count` are bound to locals and checked ([`lang.boundary_checks`]) before
--- it gives them: a `do` block, so that it ends the block it is in as the `return` did. `hoisted` is its one value where
--- that is an `if` expression the arms of which assign the local.
local function checked_return(s: Ast.Return, returned: BoundaryChecks.Bound, hoisted: Ast.IfExp?): Output
  local out = new(line_of(s.first))
  local names: mut {string} = {}
  for position = 1, returned.count do
    names[position] = G.hidden .. "r" .. tostring(position)
  end
  local bound = table.concat(names, ", ")
  if hoisted ~= nil then
    put(out, "do local " .. bound)
    add_child(out, hoisted_if(hoisted, bound .. " = (", ")"), " ", G.indent)
  else
    put(out, "do local " .. bound .. " =")
    local head: mut {Ast.Exp} = {}
    for position = 1, returned.count do
      head[position] = assert(s.values[position], "a checked return value the return does not give")
    end
    add_child(out, exps(head, line_of(assert(head[1]).first)), " ")
  end
  put(out, " " .. returned.statement .. " return " .. bound)
  local rest: mut {Ast.Exp} = {}
  for position = returned.count + 1, #s.values do
    rest[#rest + 1] = assert(s.values[position])
  end
  local after = rest[1]
  if after ~= nil then
    put(out, ",")
    add_child(out, exps(rest, line_of(after.first)), " ")
  end
  add_child(out, text(line_of(s.last), "end"), " ", G.indent)
  return out
end

local function leaf(e: Ast.Exp): Output
  local first = base_of(e).first
  local y = line_of(first)
  if (e.kind == "Name") then
    return text(y, e.text)
  elseif e.kind == "String" then
    return text(y, Lexer.text(G.tokens, first))
  elseif e.kind == "Integer" or e.kind == "Float" then
    return text(y, number_text(first))
  elseif e.kind == "Nil" then
    return text(y, "nil")
  elseif (e.kind == "Boolean") then
    return text(y, if e.value then "true" else "false" end)
  elseif e.kind == "Vararg" then
    return text(y, "...")
  elseif (e.kind == "Paren") then
    local out = new(y)
    put(out, "(")
    add_child(out, exp(e.inner), "", G.indent)
    put(out, ")")
    return out
  elseif (e.kind == "FunctionLit") then
    return function_literal(e)
  elseif (e.kind == "Table") then
    return table_literal(e)
  elseif (e.kind == "Unary") then
    local out = new(y)
    local own = UNARY_PRECEDENCE
    put(out, e.op)
    local operand = exp(e.operand)
    guard(own, e.operand, operand)
    if e.op == "not" then
      add_child(out, operand, " ", G.indent)
    else
      -- `--` would begin a comment.
      local inner = e.operand
      local nested = e.op == "-" and (inner.kind == "Unary") and inner.op == "-"
      add_child(out, operand, if nested then " " else "" end, G.indent)
    end
    return out
  elseif (e.kind == "IfExp") then
    return if_expression(e)
  end
  return new(y)
end

--- `out`, the read at `e`, wrapped in a call of `__fact` where the caller asked for the read to be checked.
local function checked_read(e: Ast.Exp, out: Output): Output
  local arguments = G.wraps[base_of(e).id]
  if arguments == nil then
    return out
  end
  local result = new(out.y)
  put(result, "_ENV.__fact(")
  add_child(result, out, "", G.indent)
  put(result, ", " .. arguments .. ")")
  return result
end

exp = function(e: Ast.Exp): Output
  local spine: mut {Ast.Exp} = {}
  local cur = e
  while true do
    local nxt = left_of(cur)
    if nxt == nil then
      break
    end
    spine[#spine + 1] = cur
    cur = nxt
  end
  local out = checked_read(cur, leaf(cur))
  while true do
    local operand = table.remove(spine)
    if operand == nil then
      break
    end
    out = checked_read(operand, combine(operand, out))
  end
  return out
end

-- Statements ------------------------------------------------------------------------------------------------------

local stat: function(s: Ast.Stat): Output

--- The text that closes a loop: `word`, after the `::continue::` that the loop's `continue` statements jump to.
local function close_text(word: string, y: integer, labelled: boolean): Output
  return text(y, if labelled then "::continue:: " .. word else word end)
end

--- Whether a `continue` ends a pass of the loop whose body is `body`: one in it, not in a loop or a function inside.
local function continues(body: Ast.Block): boolean
  return Ast.any(body, function(cur: Ast.Node): boolean
    return cur.kind == "Continue"
  end, function(cur: Ast.Node): boolean
    return not ((cur.kind == "While") or (cur.kind == "Repeat") or (cur.kind == "ForNum") or (cur.kind == "ForIn") or
      (cur.kind == "FunctionLit") or (cur.kind == "LocalFunction") or (cur.kind == "Function") or (cur.kind == "Method"))
  end)
end

--- Writes a loop's body and closing, `body_of` giving the pieces between the opening and the close.
local function loop_body(body: Ast.Block): Output, boolean
  -- A `continue` of this loop, and a `return` that ends the body.
  local last = body.stats[#body.stats]
  local outer = G.guarded
  if last ~= nil and (last.kind == "Return") and continues(body) then
    G.guarded = last
  end
  G.loops[#G.loops + 1] = false
  local out = block(body)
  -- The statements of the body leave `loops` as they found it, so the top is the entry pushed above.
  local labelled = table.remove(G.loops)
  assert(labelled ~= nil, "the loops of the body were not popped")
  G.guarded = outer
  return out, labelled
end

--- Whether the value of `s` ends in an expression, so that a line that begins with `(` after it would continue it.
local function ends_in_expression(s: Ast.Stat): boolean
  if (s.kind == "Local") then
    return #s.values > 0
  elseif s.kind == "Assign" or s.kind == "CallStat" then
    return true
  elseif (s.kind == "Return") then
    return #s.values > 0
  elseif (s.kind == "Function") then
    -- `R.goto = function() end` ends in an expression.
    return RESERVED_FIELDS[assert(s.path[#s.path]).text] == true
  elseif s.kind == "Repeat" then
    -- `until <cond>`: the condition is the last thing written.
    return true
  elseif s.kind == "Import" then
    -- `local T = require("m")` ends in a call.
    return true
  elseif s.kind == "Class" then
    -- Without a method the last thing written is `C.__index = C`; a method ends in `end`.
    for _, m in ipairs(s.members) do
      if m.kind == "Method" then
        return false
      end
    end
    return true
  end
  return false
end

--- A statement of a block with the Lua written for it.
local record WrittenStat
  stat: Ast.Stat
  out: Output
end

block = function(b: Ast.Block): Output -- checked: not_assigned
  local out = new(line_of(b.first))
  local stats = b.stats
  local children: mut {WrittenStat} = {}
  for i, s in ipairs(stats) do
    children[i] = { stat = s, out = stat(s) }
  end
  local space: string? = nil
  -- The last statement that wrote anything: one that writes nothing (a type, an unused record or import) leaves the
  -- one before it as the end of the line that a `(` would continue.
  local written: Ast.Stat? = nil
  for i, child in ipairs(children) do
    add_child(out, child.out, space, G.indent)
    -- A statement ends with a `;` where the next begins a line with `(`, which would continue it.
    if #child.out.parts > 0 then
      written = child.stat
    end
    local following = stats[i + 1]
    local ends = following ~= nil and written ~= nil and ends_in_expression(written) and
      G.tokens.text[base_of(following).first] == "(" and
      line_of(base_of(following).first) > Lexer.yend(G.tokens, base_of(written).last)
    if ends then
      put(out, ";")
      space = " "
    else
      space = "; "
    end
  end
  return out
end

--- The table of the integer enum `node`: its members in the order written, and two functions. `of` returns the member
--- an integer is, or nil: the member's own integer, so a float such as `1.0` gives `1`. `name` returns a member's
--- name. Both read a table of the names by integer, written beside the members, so the table names no global but `math`
--- for the least integer: `(function(t, names) ... return t end)({ A = 0 }, { [0] = "A" })`.
local function integer_enum_table(node: Ast.Enum): string
  local members: mut {string} = {}
  local names: mut {string} = {}
  for _, v in ipairs(node.values) do
    local n = v.number or 0
    -- The text of the least integer reads back as a float, so it is written as the name Lua gives it.
    local written = if n == math.mininteger then "math.mininteger" else string.format("%d", n) end
    members[#members + 1] = " " .. v.value .. " = " .. written
    names[#names + 1] = " [" .. written .. "] = " .. string.format("%q", v.value)
  end
  local function table_of(pieces: {string}): string
    return if #pieces == 0 then "{}" else "{" .. table.concat(pieces, ",") .. " }" end
  end
  return "(function(t, names) t.of = function(n) local k = names[n] if k ~= nil then return t[k] end return nil end; " ..
    "t.name = function(v) return names[v] end; return t end)(" .. table_of(members) .. ", " .. table_of(names) .. ")"
end

--- The nested records and integer enums of `members`, written as the table `{ A = {}, B = { C = {} }, E = { X = 0 } }`.
local function record_table(members: {Ast.Member}, schemas: boolean): string
  local pieces: mut {string} = {}
  for _, m in ipairs(members) do
    if (m.kind == "Record") then
      pieces[#pieces + 1] = " " .. m.name.name .. " = " .. record_table(m.members, true)
    elseif (m.kind == "Enum") and m.numeric == true then
      pieces[#pieces + 1] = " " .. m.name.name .. " = " .. integer_enum_table(m)
    elseif schemas and (m.kind == "Alias") and (m.type.kind == "TypeName") and #m.type.path == 1 then
      -- `type Notes = Notes` of a `local schema` of the file: the schema is a value too, which the table holds.
      local named = declaration_of(m.type)
      if named ~= nil and (named.kind == "Class") and named.schema ~= nil then
        pieces[#pieces + 1] = " " .. m.name.name .. " = " .. named.name.name
      end
    end
  end
  if #pieces == 0 then
    return "{}"
  end
  return "{" .. table.concat(pieces, ",") .. " }"
end

--- Refuses each class declared in `members`, however deep in the types around it: only a class of the file's own
--- blocks has a table to name.
local function refuse_nested_classes(members: {Ast.Member})
  for _, m in ipairs(members) do
    if (m.kind == "Class") then
      refuse("class_nested_refused", m.first, "the class `" .. m.name.name .. "` is declared inside another type, and " ..
          "has no table of its own at run time",
        "declare `" .. m.name.name .. "` beside the type around it")
    end
    if (m.kind == "Record") or (m.kind == "Class") or (m.kind == "Interface") then
      refuse_nested_classes(m.members)
    end
  end
end

--- Whether the program reads or assigns the binding `name` as a value. A record the program names only in types
--- is not written.
local function used_as_value(name: Ast.Binding): boolean
  local var = G.scoped.vars[name.id]
  return var ~= nil and (#var.reads > 0 or #var.writes > 0)
end

--- A `local record` that the program uses as a value is `local R = {}`, holding its nested records.
local function record_statement(node: Ast.Record): Output
  refuse_nested_classes(node.members)
  if not used_as_value(node.name) then
    return new(1)
  end
  local y = line_of(node.first)
  local out = new(y)
  put(out, "local")
  add_child(out, text(line_of(node.name.first), node.name.name), " ")
  put(out, " =")
  add_child(out, text(y, if #node.typeparams > 0 then "{}" else record_table(node.members, true) end), " ")
  return out
end

--- A `local enum E: integer` that the program uses as a value is `local E = { A = 0, ... }`; an enum of strings is a
--- type alone.
local function enum_statement(node: Ast.Enum): Output
  if node.numeric ~= true or not used_as_value(node.name) then
    return new(1)
  end
  local y = line_of(node.first)
  local out = new(y)
  put(out, "local")
  add_child(out, text(line_of(node.name.first), node.name.name), " ")
  put(out, " =")
  add_child(out, text(y, integer_enum_table(node)), " ")
  return out
end

--- `local type T = require("m")` is `local T = require("m")` where `T` is read or written as a value, and is erased where `T` is
--- used as a type alone. A file compiled alone also keeps the import of a name it does not use; a build that serves every module
--- (`G.served`) erases every `local type`.
local function import_statement(node: Ast.Import): Output
  local var = G.scoped.vars[node.name.id]
  if G.served and (var == nil or (#var.reads == 0 and #var.writes == 0)) then
    return new(1)
  end
  if var ~= nil and #var.reads == 0 and #var.writes == 0 and #var.type_uses > 0 then
    return new(1)
  end
  local at = node.name.last + 2
  local y = line_of(node.name.first)
  local out = new(y)
  put(out, "local")
  add_child(out, text(y, node.name.name), " ")
  put(out, " =")
  local open = at + 1
  local call = new(line_of(open))
  add_child(call, text(line_of(at), "require"), "", G.indent)
  put(call, "(")
  add_child(call, list(line_of(open), { text(line_of(open + 1), Lexer.text(G.tokens, open + 1)) }), "", G.indent)
  put(call, ")")
  add_child(out, call, " ")
  return out
end

local function local_statement(s: Ast.Local): Output
  local bound = s.bindings[1]
  -- The grammar of a `local` statement has a name.
  assert(bound ~= nil, "a local statement without a name")
  local out = new(line_of(bound.first))
  put(out, "local ")
  for i, b in ipairs(s.bindings) do
    if i > 1 then
      put_counted(out, ", ")
    end
    put_counted(out, b.name)
    local attr = b.attr
    if attr ~= nil then
      put_counted(out, " <" .. attr .. ">")
    end
  end
  local values = s.values
  local only = values[1]
  local hoisted: Ast.IfExp? = nil
  if #values == 1 and #s.bindings == 1 and only ~= nil and bound.attr == nil then
    hoisted = hoistable(only)
  end
  if hoisted ~= nil and not mentions(hoisted, bound.name) then
    -- `local x; if c then x = a else x = b end`. The arms read an outer `x` where this one is declared before them, so an
    -- `x` among them keeps the function.
    put(out, ";")
    add_child(out, hoisted_if(hoisted, bound.name .. " = ", ""), " ", G.indent)
  elseif only ~= nil then
    put(out, " =")
    add_child(out, exps(values, line_of(only.first - 1)), " ")
  end
  local check = G.fields[s.id]
  if check ~= nil then
    add_child(out, text(line_of(s.last), check), " ", G.indent)
  end
  return out
end

local function assign_statement(s: Ast.Assign): Output
  local y = line_of(s.first)
  local out = new(y)
  local target = s.targets[1]
  local only = s.values[1]
  local hoisted: Ast.IfExp? = nil
  if #s.targets == 1 and #s.values == 1 and target ~= nil and target.kind == "Name" and only ~= nil then
    hoisted = hoistable(only)
  end
  if hoisted ~= nil and target ~= nil and target.kind == "Name" then
    -- A name is no expression to evaluate before the value, so the arms may do the assigning.
    add_child(out, hoisted_if(hoisted, target.text .. " = ", ""))
    return out
  end
  -- The grammar of an assignment has a value.
  assert(only ~= nil, "an assignment without a value")
  local check = G.fields[s.id]
  if check ~= nil and line_of(s.last) == y then
    -- On one line, so nothing moves to another. Lua evaluates what the targets index before the values, so those are
    -- bound first, in order (`__cosmic_o<n>`, and `__cosmic_k<n>` for a key); then a local takes as many values as the
    -- targets would; then the checks run, and the targets are assigned through what was bound.
    put(out, "do")
    local names: mut {string} = {}
    local targets: mut {string} = {}
    for position, each in ipairs(s.targets) do
      local n = tostring(position)
      names[#names + 1] = G.hidden .. "f" .. n
      local object, key = G.hidden .. "o" .. n, G.hidden .. "k" .. n
      if (each.kind == "Field") then
        put(out, " local " .. object .. " =")
        add_child(out, exp(each.object), " ")
        targets[#targets + 1] = object .. "[" .. string.format("%q", each.name) .. "]"
      elseif (each.kind == "Index") then
        put(out, " local " .. object .. ", " .. key .. " =")
        add_child(out, exp(each.object), " ")
        put(out, ",")
        add_child(out, exp(each.key), " ")
        targets[#targets + 1] = object .. "[" .. key .. "]"
      else
        -- A name: nothing to evaluate first.
        targets[#targets + 1] = (flatten(exp(each)):gsub("^%s+", ""))
      end
    end
    local bound = table.concat(names, ", ")
    put(out, " local " .. bound .. " =")
    add_child(out, exps(s.values, y), " ")
    put(out, " " .. check .. " " .. table.concat(targets, ", ") .. " = " .. bound .. " end")
    return out
  end
  add_child(out, exps(s.targets, y))
  put(out, " =")
  add_child(out, exps(s.values, line_of(only.first - 1)), " ")
  return out
end

local function if_statement(s: Ast.If): Output
  local y = line_of(s.first)
  local out = new(y)
  local pieces: mut {Output} = {}
  for i, arm in ipairs(s.arms) do
    local ay = line_of(arm.first - 1)
    local body_y = line_of(arm.body.first)
    indent_in(ay, body_y)
    local piece = new(ay)
    put(piece, if i == 1 then "if" else "elseif" end)
    add_child(piece, exp(arm.cond), " ")
    put(piece, " then")
    add_child(piece, block(arm.body), " ")
    indent_out(ay, body_y)
    pieces[#pieces + 1] = piece
  end
  local else_body = s.else_body
  if else_body ~= nil then
    local ay = line_of(else_body.first - 1)
    local body_y = line_of(else_body.first)
    indent_in(ay, body_y)
    local piece = new(ay)
    put(piece, "else")
    add_child(piece, block(else_body), " ")
    indent_out(ay, body_y)
    pieces[#pieces + 1] = piece
  end
  for i, piece in ipairs(pieces) do
    add_child(out, piece, if i > 1 then " " else nil end, piece.y ~= y and G.indent or nil) -- checked: and_ternary
  end
  add_child(out, text(line_of(s.last), "end"), " ", G.indent)
  return out
end

local function while_statement(s: Ast.While): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "while")
  add_child(out, exp(s.cond), " ")
  put(out, " do")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  indent_out(y, body_y)
  add_child(out, close_text("end", line_of(s.last), labelled), " ", G.indent)
  return out
end

local function repeat_statement(s: Ast.Repeat): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "repeat")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  local cond = exp(s.cond)
  indent_out(y, body_y)
  -- `until` goes on its own line, not the condition's last: a condition written over lines (a function literal) follows it.
  add_child(out, close_text("until ", line_of(s.body.close), labelled), " ", G.indent)
  add_child(out, cond)
  return out
end

local function for_num_statement(s: Ast.ForNum): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "for")
  add_child(out, text(line_of(s.var.first), s.var.name), " ")
  put(out, " =")
  add_child(out, exp(s.from), " ")
  put(out, ",")
  add_child(out, exp(s.to), " ")
  local step = s.step
  if step ~= nil then
    put(out, ",")
    add_child(out, exp(step), " ")
  end
  put(out, " do")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  indent_out(y, body_y)
  add_child(out, close_text("end", line_of(s.last), labelled), " ", G.indent)
  return out
end

--- `math.maxinteger`, which an array never reaches: the bound of a loop that ends at the first nil.
local LAST_INDEX <const> = "9223372036854775807"

--- The array the generic `for` `s` loops over in order, or nil where it loops over something else: the value of a
--- `for x in list do` the checker marked, or the one argument of a call of the global `ipairs` that binds one or two names.
local function looped_list(s: Ast.ForIn): Ast.Exp?
  local only = s.iterators[1]
  if #s.iterators ~= 1 or only == nil then
    return nil
  elseif G.lists[s.id] == true then
    return only
  end
  -- A call the caller wraps in a check stays the call.
  if only.kind ~= "Call" or #only.args ~= 1 or #s.vars > 2 or G.wraps[only.id] ~= nil then
    return nil
  end
  local callee = only.callee
  if callee.kind == "Name" and callee.text == "ipairs" and G.scoped.resolved[callee.id] == nil and
      G.scoped.global_writes["ipairs"] == nil and G.wraps[callee.id] == nil then
    return only.args[1]
  end
  return nil
end

--- A loop over the array `items` as a numeric `for`, which calls nothing for an element where `ipairs` calls a C function:
--- `do local __cosmic_list = xs for i = 1, 9223372036854775807 do local x = __cosmic_list[i] if x == nil then break end ... end end`.
--- It reads what `ipairs` reads, in the same order: an index honors `__index`, and the first nil ends the loop. The array is
--- evaluated once, before the names of the loop are bound. Only the error of a value that is no table is another.
local function list_loop(s: Ast.ForIn, items: Ast.Exp): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  local held_list = G.hidden .. "list"
  put(out, "do local " .. held_list .. " =")
  add_child(out, exp(items), " ")
  -- The grammar of a `for` has a name.
  local head = assert(s.vars[1], "a for statement without a name")
  -- A list loop binds the value alone; `ipairs` gives the index first, and the value to a second name.
  local index, value = head.name, s.vars[2]
  if G.lists[s.id] == true then
    index, value = G.hidden .. "i", head
  end
  put(out, " for " .. index .. " = 1, " .. LAST_INDEX .. " do")
  local read = held_list .. "[" .. index .. "]"
  if value ~= nil then
    put(out, " local " .. value.name .. " = " .. read)
    read = value.name
  end
  put(out, " if " .. read .. " == nil then break end")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  indent_out(y, body_y)
  add_child(out, close_text("end end", line_of(s.last), labelled), " ", G.indent)
  return out
end

local function for_in_statement(s: Ast.ForIn): Output
  local items = looped_list(s)
  if items ~= nil then
    return list_loop(s, items)
  end
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "for")
  local names: mut {Output} = {}
  for i, b in ipairs(s.vars) do
    names[i] = text(line_of(b.first), b.name)
  end
  -- The grammar of a `for` has a name and an iterator.
  local head = s.vars[1]
  local iterator = s.iterators[1]
  assert(head ~= nil and iterator ~= nil, "a for statement without a name or an iterator")
  add_child(out, list(line_of(head.first), names), " ")
  put(out, " in")
  add_child(out, exps(s.iterators, line_of(iterator.first)), " ")
  put(out, " do")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  indent_out(y, body_y)
  add_child(out, close_text("end", line_of(s.last), labelled), " ", G.indent)
  return out
end

--- The test of the local `name` for the type `t`, on the line `y`: a test for each member of a union, joined by `or`.
local function held_test(t: Ast.Type, name: string, y: integer): Output
  local members = union_members(t, 32) or { t }
  local out = new(y)
  for i, member in ipairs(members) do
    if i > 1 then
      put(out, " or ")
    end
    add_child(out, type_test(member, text(y, name), y, nil, name), "", G.indent)
  end
  return out
end

--- A `match`: the value is held in a local, and each arm is a test of it for the arm's type, in order, which
--- binds the arm's name to it. `| _` is the `else`.
local function match_statement(s: Ast.Match): Output
  G.matches = G.matches + 1
  local y = line_of(s.first)
  local out = new(y)
  local held = G.held_match .. tostring(G.matches)
  put(out, "do local " .. held .. " =")
  add_child(out, exp(s.scrutinee), " ")
  local pieces: mut {Output} = {}
  for k, arm in ipairs(s.arms) do
    local ay = line_of(arm.first)
    local body_y = line_of(arm.body.first)
    indent_in(ay, body_y)
    local piece = new(ay)
    local pat = arm.pat
    local every = pat == nil
    if pat ~= nil then
      -- `| any v` takes every value left, as `| _` does.
      local t = through_aliases(pat.type, 32)
      every = (t.kind == "TypeName") and #t.path == 1 and t.path[1] == "any"
    end
    if pat ~= nil and not every then
      put(piece, if k == 1 then "if" else "elseif" end)
      add_child(piece, held_test(pat.type, held, ay), " ")
      put(piece, " then")
      local name = pat.name
      if name ~= nil then
        put(piece, " local " .. name.name .. " = " .. held)
      end
    else
      put(piece, if k == 1 then "if true then" else "else" end)
      local name = if pat ~= nil then pat.name else nil end
      if name ~= nil then
        put(piece, " local " .. name.name .. " = " .. held)
      end
    end
    add_child(piece, block(arm.body), " ")
    indent_out(ay, body_y)
    pieces[k] = piece
  end
  for _, piece in ipairs(pieces) do
    add_child(out, piece, " ", if piece.y ~= y then G.indent else nil end)
  end
  add_child(out, text(line_of(s.last), if #pieces > 0 then "end end" else "end" end), " ", G.indent)
  return out
end

--- A method of the class `class`: `function C.name(self, ...)` on the line of the method.
local function method_statement(class: Ast.Class, m: Ast.Method): Output
  local y = line_of(m.first)
  local body = m.body
  local outer = G.loops
  G.loops = {}
  indent_in(y, line_of(body.first))
  local out = new(y)
  put(out, "function")
  add_child(out, text(y, class.name.name), " ")
  put(out, ".")
  add_child(out, text(line_of(m.name.first), m.name.name))
  put(out, "(")
  add_child(out, params_of(m.name.last + 1, m.params))
  put(out, ")")
  local check = G.checks[m.id]
  if check ~= nil then
    put(out, " " .. check)
  end
  add_child(out, block(body), " ")
  indent_out(y, line_of(body.first))
  add_child(out, text(line_of(body.close), "end"), " ", G.indent)
  G.loops = outer
  return out
end

--- A `class` as its table, which is its methods' and the metatable of its values (`__index` is the table; a method
--- named `__close`, `__gc`, `__tostring`, `__lt` or `__le` is that metamethod), and then each method.
local function class_statement(s: Ast.Class): Output
  local name = s.name.name
  local y = line_of(s.first)
  local out = new(y)
  put(out, "local")
  add_child(out, text(line_of(s.name.first), name), " ")
  put(out, " =")
  if s.schema ~= nil then
    -- `local schema Name [[DDL]]` is a [`Sqlite.Schema`] of its DDL, written as a table: the checker has read the DDL,
    -- so a load requires no module and runs no database, and a module the boot's seed holds may declare one. The first
    -- open or hold of the schema reads its tables.
    local at = s.name.last + 1
    put(out, " { ddl = ")
    local value = s.schema_value
    if value ~= nil then
      add_child(out, exp(value))
    else
      add_child(out, text(line_of(at), Lexer.text(G.tokens, at)))
    end
    put(out, " }")
    return out
  end
  add_child(out, text(y, if #s.typeparams > 0 then "{}" else record_table(s.members, false) end), " ")
  put(out, "; " .. name .. ".__index = " .. name)
  refuse_nested_classes(s.members)
  for _, m in ipairs(s.members) do
    if (m.kind == "Method") then
      add_child(out, method_statement(s, m), "; ", G.indent)
    end
  end
  local named = G.fields[s.id]
  if named ~= nil then
    put(out, " " .. named)
  end
  return out
end

stat = function(s: Ast.Stat): Output
  local first = base_of(s).first
  if (s.kind == "Local") then
    return local_statement(s)
  elseif (s.kind == "Assign") then
    return assign_statement(s)
  elseif (s.kind == "CallStat") then
    return exp(s.call)
  elseif (s.kind == "LocalFunction") then
    local y = line_of(first)
    local outer = G.loops
    G.loops = {}
    indent_in(y, line_of(s.fn.body.first))
    local out = new(y)
    put(out, "local function")
    add_child(out, text(line_of(s.name.first), s.name.name), " ")
    put(out, "(")
    function_rest(out, y, s.fn)
    G.loops = outer
    return out
  elseif (s.kind == "Function") then
    local y = line_of(first)
    local outer = G.loops
    G.loops = {}
    indent_in(y, line_of(s.fn.body.first))
    local out = new(y)
    local name = assert(s.path[#s.path])
    local head = assert(s.path[1])
    if RESERVED_FIELDS[name.text] == true then
      -- `function R.goto()` is no Lua 5.5.
      add_child(out, text(line_of(head.first), head.text))
      add_child(out, text(line_of(name.first), "[\"" .. name.text .. "\"]"))
      put(out, " = function(")
    else
      put(out, "function")
      add_child(out, text(line_of(head.first), head.text), " ")
      put(out, ".")
      add_child(out, text(line_of(name.first), name.text))
      put(out, "(")
    end
    function_rest(out, y, s.fn)
    G.loops = outer
    return out
  elseif (s.kind == "Return") then
    local only = s.values[1]
    local hoisted = if #s.values == 1 and only ~= nil then hoistable(only) else nil end
    local returned = G.returns[s.id]
    if returned ~= nil then
      return checked_return(s, returned, hoisted)
    end
    if hoisted ~= nil then
      -- The `return` of each arm ends the block as this one did, so a loop's `::continue::` may follow.
      return hoisted_if(hoisted, "return (", ")")
    end
    local out = new(line_of(first))
    local wrapped = G.guarded == s
    put(out, if wrapped then "do return" else "return" end)
    local values = s.values
    if #values > 0 then
      add_child(out, exps(values, line_of(assert(values[1]).first)), " ")
    end
    if wrapped then
      add_child(out, text(line_of(s.last), "end"), " ", G.indent)
    end
    return out
  elseif (s.kind == "Do") then
    local y = line_of(first)
    local body_y = line_of(s.body.first)
    indent_in(y, body_y)
    local out = new(y)
    put(out, "do")
    add_child(out, block(s.body), " ")
    indent_out(y, body_y)
    add_child(out, text(line_of(s.last), "end"), " ", G.indent)
    return out
  elseif s.kind == "Break" then
    return text(line_of(first), "break")
  elseif s.kind == "Continue" then
    -- A `continue` outside a loop is refused where the loop is parsed; it marks nothing here.
    if #G.loops > 0 then
      G.loops[#G.loops] = nil
      G.loops[#G.loops + 1] = true
    end
    return text(line_of(first), "goto continue")
  elseif (s.kind == "While") then
    return while_statement(s)
  elseif (s.kind == "Repeat") then
    return repeat_statement(s)
  elseif (s.kind == "If") then
    return if_statement(s)
  elseif (s.kind == "ForNum") then
    return for_num_statement(s)
  elseif (s.kind == "ForIn") then
    return for_in_statement(s)
  elseif (s.kind == "Match") then
    return match_statement(s)
  elseif (s.kind == "Record") then
    return record_statement(s)
  elseif (s.kind == "Import") then
    return import_statement(s)
  elseif (s.kind == "Enum") then
    return enum_statement(s)
  elseif (s.kind == "Class") then
    return class_statement(s)
  elseif (s.kind == "Interface") then
    refuse_nested_classes(s.members)
  end
  -- An interface, an enum of strings and an alias are types only; a failed production's [`Ast.Error`] node is a refusal the parser already made.
  return new(1)
end

function Codegen.inputs_of(checked: Check.Checked, lowered: Declarations.Lowered): Codegen.Inputs
  local classes: mut {integer: string} = {}
  for id, decl in pairs(checked.literals) do
    classes[id] = decl.name
  end
  local enums: mut {integer: {string}} = {}
  for id, t in pairs(lowered.types) do
    local body: Types.Body? = nil
    if (t.tag == "named") and not t.value and t.decl.kind == "enum" then
      body = t.decl.body
    end
    if body ~= nil then
      enums[id] = body.values
    end
  end
  return { classes = classes, enums = enums, spreads = checked.spreads, tags = checked.tags, lists = checked.lists }
end

--- Makes `inputs` what the generation reads, each field not given its default.
local function take(inputs: Codegen.Inputs)
  G.truthy, G.served = inputs.truthy or Truthy.never_false, inputs.served == true
  G.classes, G.enums, G.kinds, G.tags = inputs.classes or {}, inputs.enums or {}, inputs.kinds or {}, inputs.tags or {}
  G.wraps, G.checks = inputs.wraps or {}, inputs.checks or {}
  G.returns, G.fields = inputs.returns or {}, inputs.fields or {}
  G.spreads, G.lists, G.receivers = inputs.spreads or {}, inputs.lists or {}, inputs.receivers or {}
end

function Codegen.generate(chunk: Ast.Chunk, scoped: Scopes.Scoped, inputs?: Codegen.Inputs): Codegen.Generated
  take(inputs or {})
  G.tokens, G.scoped = chunk.tokens, scoped
  G.hidden = Scopes.unused_name(scoped, "__cosmic_")
  G.held_match, G.held_value = Scopes.unused_name(scoped, "__m"), Scopes.unused_name(scoped, "__v")
  G.guarded = nil
  G.indent, G.saved, G.errors, G.loops, G.declarations, G.matches = 0, {}, {}, {}, nil, 0
  G.body = chunk.body
  local out = block(chunk.body)
  local whole = new(1)
  add_child(whole, out)
  local written = (flatten(whole):gsub(" *\n", "\n"))
  if next(G.wraps) ~= nil then
    -- On the first line, which moves none. A chunk with wraps defines the global the wraps call where it has none, so that
    -- it runs in a process where nothing else did.
    written = "if not __fact then __fact = function(v) return v end end " .. written
  end
  local errors = G.errors
  G.tokens, G.saved, G.errors, G.loops, G.declarations, G.body = NO_TOKENS, {}, {}, {}, nil, nil
  take({})
  return { text = written, errors = errors }
end

return Codegen
