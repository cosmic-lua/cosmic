--- The code generator for the checker's grammar. It writes the syntax tree [`lang.parser`] builds as Lua.
---
--- A statement on source line N lands on line N, and types are erased. Every construct uses one layout: the same
--- indent, `; ` between statements on one line, a trailing `,` in a multi-line table, and `type(x) == "string"` for
--- `x is string`. A binary operator, field, index, call or test lands on the line of its operator token. Every other
--- node lands on the line of its first token. No comment or type is written. A trailing `;` is not a tree node and is
--- not written, except when the next statement begins a line with `(`, which would otherwise continue the previous
--- statement.
---
--- Where a direct rewrite would not be Lua or would change what the program means:
---
--- * A `-` before a `-` gets a space, as `--` begins a comment.
--- * A test whose type is on a later line than its value is not broken inside the quotes of the type.
--- * A test of a union alias tests each member as what that member stands for (a named member is not tested as a
---   table). A value that is not a name is evaluated once, in a function called on the spot. An alias of `integer`,
---   `true` or `false` tests for that.
--- * An operand of a comparison that is a test is in parentheses.
--- * An `if` expression is `c and a or b` only when every value is truthy ([`Codegen.Inputs`]'s `truthy`). Otherwise,
---   as the sole value of a `local`, a plain assignment to a name or a `return`, it becomes an `if` statement that
---   assigns or returns in each arm. Anywhere else it becomes a function called on the spot. Both forms handle false
---   and nil values.
--- * A method call `v:m(...)` on a record's function becomes `R.m(v, ...)` on the record's table
---   ([`Codegen.Inputs`]'s `receivers`), because a record value does not hold its functions. A receiver that is a
---   call is wrapped in parentheses.
--- * A `return` at the end of a loop that a `continue` jumps to becomes `do return ... end`, because a label cannot
---   follow a `return`.
--- * A field, a key or a function of a record named `goto` or `global`, which Lua 5.5 reserves, is `x["goto"]`,
---   `["goto"] = v` and `R["goto"] = function() end`.
---
--- A `continue` becomes `goto continue`. The enclosing loop ends with `::continue::` on the line of its `end` (or
--- `until`), so no line moves.
---
--- A loop over the global `ipairs` becomes a numeric `for` that stops at the first nil, inside a `do` block that
--- holds the array. It calls no iterator for an element.
---
--- * A `class` becomes its method table, which is also the metatable of its values. The `class` line emits
---   `local C = {}; C.__index = C`, and each method line emits `function C.name(self, ...)`. A method named
---   `__close`, `__gc`, `__tostring`, `__lt` or `__le` is the metamethod of that name. Values use the reserved syntax
---   of the patched parser ([`patch/lua/`]), which accepts it only when loaded through [`internal.cosmic.compiled`].
---   `{ ... } @ C` constructs a table with `C` as its metatable, and `@v == C` implements `v is C`, where `@v` reads
---   the metatable of `v`. The checker decides which table literals construct a class value ([`lang.check`]'s
---   [`Checked.literals`]), and the caller passes them in [`Codegen.Inputs`]'s `classes`. Any other literal is a
---   plain table.
---
--- Constructs that Lua cannot yet represent are refused with an [`Error`] and omitted from the output: specifically,
--- a `class` declared inside another type (`class_nested_refused`), which has no table of its own at run time.
---
--- [`generate`] needs the names resolved by [`lang.scopes`]. A `local record R` is written as `local R = {}` only
--- when `R` is read as a value. An `is` test uses the caller's [`Codegen.Inputs`]'s `types` and `tags`, and falls
--- back to testing for a table without them. A class is tested through the local of its name, which holds its table,
--- so the checker refuses an `is` test for a class that this module does not declare (`class_scope`).
---
--- The generator keeps its state in its own table, so it is not re-entrant. It runs one generation at a time, as
--- cosmic runs on one thread.

-- The reserved forms are accepted only when loaded through [`internal.cosmic.compiled`]. The `load` that a program or
-- a chunk of text calls refuses them ("'@' is read only in the Lua the compiler writes"), because `@v` reads a
-- metatable regardless of `__metatable`.
--
-- TODO: reach the table of a class from another module, for a class literal or an `is` test, once the checker has a
-- use for one ([`lang.check`]'s `class_scope` refuses both). The table is that module's own local.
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
  --- Identifies a refusal so callers do not parse `msg`. Each value is a [`SyntaxCodes.GeneratorCode`], whose rows
  --- state the rule, why it holds and the fix.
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

  --- Information about a program beyond its syntax. When a field is omitted, the generator uses the syntax alone.
  --- Maps are keyed by node id.
  record Inputs
    --- Reports whether an expression can never be false or nil. An `if` expression whose values are all truthy
    --- becomes `c and a or b`. Any other becomes a function called on the spot, which handles false and nil values.
    --- By default, only what the syntax shows is truthy ([`Truthy.never_false`]).
    mut truthy?: function(e: Ast.Exp): boolean
    --- Maps each table literal node to the name of the class it constructs (from [`Check.Checked`]'s `literals`).
    mut classes?: {integer: string}
    --- Maps each type node to the type it stands for ([`Declarations.Lowered`]'s `types`), which determines what
    --- `v is T` tests. An enum test checks membership, `(v == "a" or v == "b")`, not `type(v) == "string"`, because
    --- an arbitrary string is not a member of the enum.
    mut types?: {integer: Types.Type}
    --- The arguments after its value of a call of `__fact` that wraps an expression, by the expression: `__fact(v,
    --- <arguments>)`, which a run that checks what [`lang.check`] concluded of a read defines. A chunk with any begins with a
    --- definition of it that returns `v`, where none is (a process that installed no hook, a module loaded before the
    --- worker installs its own), as `(__cosmic_tc or select)` returns it; a call that begins a line is no call of the line
    --- above.
    mut wraps?: {integer: string}
    --- Whether the Lua is for a build that serves every module. When true, the generator drops every `local type`
    --- import that the file does not read or write as a value. A file compiled alone drops only imports used as types
    --- and keeps `require` for the rest.
    mut served?: boolean
    --- Maps each function ([`Ast.Fn`] or a class's [`Ast.Method`]) to the statement that checks its parameters
    --- ([`lang.boundary_checks`]). It is written right after the `)` that ends the parameters on the same line, so no
    --- line moves and the body stays as written. Nothing wraps a `return`, and tail calls stay tail calls.
    mut checks?: {integer: string}
    --- Maps each table literal node to the field names copied by its leading spread, in record declaration order
    --- ([`Check.Checked`]'s `spreads`). When the spread is a name, the literal becomes a table copying those fields.
    --- Otherwise it becomes a function called on the spot with the spread value and the other items' values. Each
    --- expression is evaluated once, in the order written.
    mut spreads?: {integer: {string}}
    --- The table literals with a leading spread that copies the entries of a map, by node id ([`Check.Checked`]'s
    --- `map_spreads`). Each becomes a function called on the spot, as above, whose loop copies every entry.
    mut map_spreads?: {integer: boolean}
    --- The binding of the module that each record extends, by the id of the record's node
    --- ([`Declarations.Lowered`]'s `extended`). The table of the record starts as a copy of the module's.
    mut extended?: {integer: integer}
    --- Maps each tested type node to how `v is R` tests a record by its tag ([`Check.Checked`]'s `tags`).
    mut tags?: {integer: {string}}
    --- Maps each [`Ast.Return`] node to the check for its returned values ([`lang.boundary_checks`]). Values up to
    --- the last checked one are bound to locals in a `do` block on their original lines. The statement checks them,
    --- and `return` returns those locals and the values after them.
    mut returns?: {integer: BoundaryChecks.Bound}
    --- The statement that checks the fields an [`Ast.Assign`] writes, or the locals an [`Ast.Local`] declares
    --- ([`lang.boundary_checks`]). For a one-line assignment, a `do` block binds what its targets index and then its
    --- values to `__cosmic_f1` onward, checks them with the statement, and assigns the locals to the targets. A
    --- multi-line assignment is written as it is. For an [`Ast.Local`], the statement is written after the
    --- declaration.
    mut fields?: {integer: string}
    --- The Lua expression that reaches the record table (`R`, `M.R`, `require("m")`) for a method call `v:m(...)`, by
    --- the call ([`Check.Checked`]'s `receivers`). The call is written as `R.m(v, ...)`, because a record value holds
    --- only its fields.
    mut receivers?: {integer: string}
  end

  --- Generates Lua for `chunk`, using `scoped` ([`lang.scopes`]'s `build`) and `inputs`. `chunk` must be a parsed
  --- program with no errors.
  generate: function(chunk: Ast.Chunk, scoped: Scopes.Scoped, inputs?: Inputs): Generated

  --- Returns `classes`, `types`, `spreads`, `tags` and `lists` from the checker result (`checked`) and lowered
  --- declaration types (`lowered`). The caller fills the other fields.
  inputs_of: function(checked: Check.Checked, lowered: Declarations.Lowered): Inputs

  --- Returns `lua` without `continue` layout: deletes the `::continue::` that ends a loop and strips trailing blanks
  --- from each line. Two texts that are equal after this are the same Lua, line for line.
  compared: function(lua: string): string

  --- Every [`Code`], in the row order of [`SyntaxCodes.generator`].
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

--- A piece of generated Lua and the source lines it spans. `y` is its starting line and `h` is its line-break count.
--- Each part is text or a nested piece.
local record Output
  mut y: integer
  mut h: integer
  parts: mut {string | Output}
end

--- State for one generation. Functions assign fields on `G` rather than module locals, so every function reads the
--- same `G`.
local record State
  mut tokens: Lexer.Tokens
  mut scoped: Scopes.Scoped
  --- Current indent level, and indents saved by nodes written on one line.
  mut indent: integer
  mut saved: mut {integer}
  mut errors: mut {Codegen.Error}
  --- For each enclosing loop in the current function (innermost last), whether a `continue` ends its pass.
  mut loops: mut {boolean}
  --- Variable ids declared by `local schema` statements written so far.
  mut schemas: mut {integer: boolean}
  --- Whether an expression can be neither false nor nil.
  mut truthy: function(e: Ast.Exp): boolean
  --- The `return` ending a loop body that a `continue` jumps to the end of. Because no label may follow a `return` in
  --- its block, it is written as `do return ... end`.
  mut guarded: Ast.Node?
  --- Class name constructed by each table literal, by literal id.
  mut classes: {integer: string}
  --- The type a type node stands for, by the id of the node.
  mut types: {integer: Types.Type}
  --- Extra arguments (after the value) for the `__fact` call wrapping a read, by node id.
  mut wraps: {integer: string}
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
  --- The table literals whose spread copies the entries of a map, by the id of the literal.
  mut map_spreads: {integer: boolean}
  --- The binding of the module that a record extends, by the id of the record.
  mut extended: {integer: integer}
  --- The Lua expression for the record table of a method call, by call id.
  mut receivers: {integer: string}
  --- Prefixes for variables the generator adds around the program's code, chosen so none is a name in the chunk
  --- ([`Scopes.unused_name`]): `__cosmic_`, and `__v` for the parameter that holds an `is` value.
  mut hidden: string
  mut held_value: string
end

local NO_TOKENS <const>: Lexer.Tokens = Lexer.lex("", "").tokens

local G: State = {
  tokens = NO_TOKENS, scoped = { vars = {}, list = {}, resolved = {}, globals = {}, global_writes = {}, errors = {}, unlisted = {}, unlisted_members = {} },
  indent = 0, saved = {}, errors = {}, loops = {}, schemas = {},
  truthy = Truthy.never_false, guarded = nil, classes = {}, types = {}, wraps = {}, tags = {}, served = false,
  checks = {}, returns = {}, fields = {}, spreads = {}, map_spreads = {}, extended = {}, receivers = {},
  hidden = "", held_value = "",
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

--- Appends `child` if non-empty, placed on the line it begins on. Writes a line break for each line `child` is below
--- `out`'s current line, or `space` otherwise. Writes `indent` before `child` when it is on its own line or when
--- there is no `space`.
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

--- Returns the text of `out` and what it holds, using an explicit stack. A chain of a hundred thousand operands nests
--- that deep. Two tables hold the surrounding pieces and the index of the next part of each, so a piece makes no
--- table.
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

--- Enters a node that holds a block, where `y` is the node's starting line and `child_y` is its first child's
--- starting line. A child on another line is one indent deeper. A child on the same line is written with no indent.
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

--- Words reserved by Lua 5.5. The grammar allows all of them as a field, key or record function name, so generated
--- Lua indexes them with a string (`t["end"]`).
local RESERVED_FIELDS <const>: mut {string: boolean} = {}
for _, word in ipairs(Lexer.lua_words) do
  RESERVED_FIELDS[word] = true
end

-- Types -------------------------------------------------------------------------------------------------------------

--- One test of a value: `type(v)` is `word`, or for `integer`, `true`, `false` and `nil`, the value is one. If
--- `values` is set, the value is one of them. If `class` is set, its metatable is the class of that name.
local record Shape
  word: string
  values?: {string}
  class?: string
end

--- The word a test for an atom is written by. Any other atom is tested as a table.
local WORDS <const>: {string: string} = {
  integer = "integer", number = "number", string = "string", boolean = "boolean",
  ["true"] = "true", ["false"] = "false", ["nil"] = "nil",
}

--- Returns the test for a non-union type `t`.
local function shape_of(t: Types.Type): Shape
  if (t.tag == "fn") then
    return { word = "function" }
  elseif (t.tag == "named") then
    local decl = t.decl
    if decl.kind == "enum" then
      local body = decl.body
      return { word = "string", values = if body ~= nil then body.values else nil end }
    elseif decl.kind == "class" then
      return { word = "table", class = decl.name }
    elseif decl.kind == "integer_enum" then
      return { word = "number" }
    elseif decl.kind == "userdata" then
      return { word = "userdata" }
    end
  end
  return { word = WORDS[t.tag] or "table" }
end

--- Returns the tests (joined by `or`) for the type at `node`, one per union member. A type not recorded by the
--- checker is tested as a table.
local function shapes_of(node: Ast.Type): {Shape}
  local t = G.types[node.id]
  if t == nil then
    return { { word = "table" } }
  elseif (t.tag == "union") then
    local shapes: mut {Shape} = {}
    for i, member in ipairs(t.members) do
      shapes[i] = shape_of(member)
    end
    if t.nilable then
      shapes[#shapes + 1] = { word = "nil" }
    end
    return shapes
  end
  return { shape_of(t) }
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

--- Returns whether every arm value of `node` (except `else`) is truthy, so the `if` expression can be written as
--- `c and a or b`.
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
    if #shapes_of(e.type) > 1 then
      -- A test for each member, or a function called on the spot where the value is no name.
      local value = e.value
      return if value.kind == "Name" then PRECEDENCE["or"] else nil end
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

local left_of = Ast.left_of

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

--- Forward declaration for the expression, block and statement emitters, called by part helpers defined before them.
local record Make
end

--- Returns `items` joined by `,`, starting on line `y`. Used for call arguments and statement value lists.
local function list(y: integer, items: {Output}): Output
  local out = new(y)
  local space: string? = nil
  for i, child in ipairs(items) do
    if i > 1 then
      put(out, ",")
      space = " "
    end
    add_child(out, child, space, if child.y ~= y then G.indent else nil end)
  end
  return out
end

local function exps(values: {Ast.Exp}, y: integer): Output
  local outs: mut {Output} = {}
  for i, value in ipairs(values) do
    outs[i] = Make.exp(value)
  end
  return list(y, outs)
end

--- The number's text, without its digit separators.
local function number_text(token: integer): string
  local word = assert(G.tokens.text[token], "a number token the lexer did not make")
  return (word:gsub("_", ""))
end

--- Returns the function parameters as they appear in `(`...`)` at token `open`.
local function params_of(open: integer, params: {Ast.Param}): Output
  local outs: mut {Output} = {}
  for i, p in ipairs(params) do
    local name = p.name
    outs[i] = text(line_of(p.first), if name ~= nil then name.name else "..." end)
  end
  return list(line_of(open), outs)
end

--- Formats one item of a table literal.
local function item(it: Ast.Item): Output
  local y = line_of(it.first)
  local out = new(y)
  if (it.kind == "Named") then
    add_child(out, text(y, if RESERVED_FIELDS[it.name] == true then "[\"" .. it.name .. "\"]" else it.name end))
    put(out, " = ")
    add_child(out, Make.exp(it.value))
  elseif (it.kind == "Keyed") then
    put(out, "[")
    local key = Make.exp(it.key)
    if begins_long(it.key) then
      table.insert(key.parts, 1, " ")
      put(key, " ")
    end
    add_child(out, key)
    put(out, "] = ")
    add_child(out, Make.exp(it.value))
  elseif (it.kind == "Positional") then
    add_child(out, Make.exp(it.value))
  end
  return out
end

local LUA_WORDS <const>: {string: boolean} = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true, ["end"] = true, ["false"] = true,
  ["for"] = true, ["function"] = true, ["goto"] = true, ["global"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
  ["nil"] = true, ["not"] = true, ["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

--- Returns the Lua spelling of a field name for a table constructor (`key`) and for indexing `s` (`.key` or
--- `["key"]`).
local function field_spelling(name: string): string, string
  if name:match("^[%a_][%w_]*$") ~= nil and LUA_WORDS[name] ~= true then
    return name, "." .. name
  end
  local quoted = string.format("%q", name)
  return "[" .. quoted .. "]", "[" .. quoted .. "]"
end

--- Returns the field name given by a record literal item (`name = v` or `["name"] = v`), or nil if none.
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

--- Emits `{ ...source, a = 1 }` when `source` is a name as one constructor, `{ b = source.b, a = 1 }`. Because
--- constructor items evaluate in order, the copied fields are read before any later value runs, and a name can be
--- read once per field. Fields set after the spread are not copied.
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
      add_child(copy, Make.exp(source))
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

--- Emits `{ ...source, a = 1 }` when `source` is not a name. One immediately called function makes the copy, and a
--- second sets the fields after the spread:
--- `(function(c, v1) c.a = v1 return c end)((function(s) return { a = s.a, b = s.b } end)(source), 1)`. Arguments
--- evaluate in order, so `source` evaluates once and is copied before any later value runs. A value that changes
--- `source` does not change the copy, and later values evaluate in place with the enclosing function's varargs. The
--- copy uses the record's declared `fields`, not whatever the source table holds. Assigning a field of the fresh copy
--- is not a write to a fixed field, because the checker has passed the literal.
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
  add_child(out, Make.exp(spread.value))
  put(out, ")")
  for i, it in ipairs(items) do
    if i > 1 then
      put(out, ",")
      local child = Make.exp(it.value)
      add_child(out, child, " ", if child.y ~= y then G.indent else nil end)
    end
  end
  indent_out(y, child_y)
  add_child(out, text(yend, if #sets == 0 then "" else ")" end), "", G.indent)
  return out
end

--- A function that returns a new table with the entries of its argument. `next` is the global, because no local may
--- have that name (`shadows`).
local COPY <const> = "(function(s) local c = {} for k, v in next, s do c[k] = v end return c end)"

--- Emits `{ ...source, a = 1, [k] = v }` when `source` is a map, as [`spread_literal`] does for a record:
--- `(function(c, v1, k2, v2) c.a = v1 c[k2] = v2 return c end)((function(s) local c = {} for k, v in next, s do c[k] = v end return c end)(source), 1, k, v)`.
--- A key that is a string literal is written in the function. Any other key is an argument before its value, so keys
--- and values evaluate in the order written.
local function map_spread(node: Ast.Table, spread: Ast.Spread): Output
  local y = line_of(node.first)
  local yend = line_of(node.last)
  local params: mut {string} = { "c" }
  local sets: mut {string} = {}
  local given: mut {Ast.Exp} = {}
  for i, it in ipairs(node.items) do
    if i > 1 then
      local n = tostring(i - 1)
      local name = given_name(it)
      if name ~= nil then
        local _, at = field_spelling(name)
        sets[#sets + 1] = "c" .. at .. " = v" .. n
      elseif it.kind == "Keyed" then
        params[#params + 1] = "k" .. n
        given[#given + 1] = it.key
        sets[#sets + 1] = "c[k" .. n .. "] = v" .. n
      end
      params[#params + 1] = "v" .. n
      given[#given + 1] = it.value
    end
  end
  local copy = COPY .. "("
  local out = new(y)
  if #sets == 0 then
    put(out, copy)
  else
    put(out, "(function(" .. table.concat(params, ", ") .. ") " .. table.concat(sets, " ") .. " return c end)(" .. copy)
  end
  local child_y = line_of(spread.first)
  indent_in(y, child_y)
  add_child(out, Make.exp(spread.value))
  put(out, ")")
  for _, one in ipairs(given) do
    put(out, ",")
    local child = Make.exp(one)
    add_child(out, child, " ", if child.y ~= y then G.indent else nil end)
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
  if spread ~= nil and (spread.kind == "Spread") and G.map_spreads[node.id] == true then
    return map_spread(node, spread)
  end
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
    add_child(out, child, " ", if child.y ~= y then G.indent else nil end)
    if i < #children or yend ~= y then
      put(out, ",")
    end
  end
  indent_out(y, child_y)
  add_child(out, text(yend, "}" .. made), " ", G.indent)
  return out
end

--- Writes a function's parameters and body after its `function` token or name. `head` and the opening `(` are already
--- written.
local function function_rest(out: Output, y: integer, fn: Ast.Fn)
  local body = fn.body
  local body_y = line_of(body.first)
  add_child(out, params_of(fn.first, fn.params))
  put(out, ")")
  local check = G.checks[fn.id]
  if check ~= nil then
    put(out, " " .. check)
  end
  add_child(out, Make.block(body), " ")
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

--- Appends to `out` a test that `read` of a value matches one of `literals` (Lua strings), such as `v == "a"` or
--- `(v == "a" or v == "b")`. Because the value is a name, it is read for each literal: `first` is the first read, and
--- `again` writes the rest.
local function one_of(out: Output, first: Output, again: function(): Output, read: string, literals: {string})
  if #literals == 0 then
    -- An empty enum has no members, so the result is always false while still performing the read for checked runs.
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

--- Returns the `shape` test for `value` on line `y`, or the tag test from [`Codegen.Inputs`]'s `tags` for the type at
--- `node`. `operand` is the expression `value` writes, wrapped in parentheses by a prefix operator when `operand`
--- binds looser.
local function type_test(node: Ast.Type, shape: Shape, value: Output, y: integer, operand?: Ast.Exp, held?: string): Output
  local out = new(y)
  --- Returns the value read again, as a name or as the parameter that holds it. A checked run checks only its first
  --- read.
  local function again(): Output
    if operand ~= nil and operand.kind == "Name" then
      return text(line_of(operand.first), operand.text)
    end
    return text(y, held or G.held_value)
  end
  local tag = G.tags[node.id]
  if tag ~= nil then
    -- A record value is a table. When the value may be another record, the test also checks the tag value or a field
    -- that only this record has.
    local field = tag[1] or ""
    -- Only a field test after the table test needs parentheses. The plain table test matches an untagged type's test,
    -- so the Lua is the same with or without tag declarations. The boot compiles the seed with no declarations
    -- ([`core/bridge.lua`]), and `cosmic compile` uses the binary's.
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
        -- A field that only this record has, which no other record holds.
        add_child(out, again(), "", G.indent)
        put(out, read .. " ~= nil")
      else
        one_of(out, again(), again, read, members)
      end
    end
    if field ~= "" then put(out, ")") end
    return out
  end
  local class, values, word = shape.class, shape.values, shape.word
  if class ~= nil then
    if operand ~= nil then
      guard(UNARY_PRECEDENCE, operand, value)
    end
    put(out, "@")
    add_child(out, value, "", G.indent)
    put(out, " == " .. class)
  elseif values ~= nil then
    -- A string that is the type's kind is no member of an enum: the test is for the values.
    local members: mut {string} = {}
    for i, v in ipairs(values) do
      members[i] = Lexer.lua_string(v)
    end
    one_of(out, value, again, "", members)
  elseif word == "integer" then
    put(out, "math.type(")
    add_child(out, value, "", G.indent)
    put(out, ") == \"integer\"")
  elseif word == "nil" or word == "true" or word == "false" then
    add_child(out, value, "", G.indent)
    put(out, " == " .. word)
  else
    put(out, "type(")
    add_child(out, value, "", G.indent)
    put(out, ") == \"" .. word .. "\"")
  end
  return out
end

--- Writes a `v is T` test. When `T` is a union (through an alias), it joins a test for each member with `or`. If `v`
--- is not a name, it binds `v` to a parameter of an immediately called function so `v` is evaluated once.
local function is_test(node: Ast.IsTest, value: Output): Output
  local value_node = node.value
  local shapes = shapes_of(node.type)
  -- A type has one shape at least, a union two.
  local first = assert(shapes[1])
  local tag = G.tags[node.type.id]
  local rereads = (tag ~= nil and (tag[1] or "") ~= "") or first.values ~= nil
  if #shapes == 1 and rereads and not ((value_node.kind == "Name")) then
    -- Testing a tag field or an enum reads the value more than once. Bind it to a parameter of an immediately called
    -- function.
    local held_out = new(line_of(node.value.last + 1))
    put(held_out, "(function(" .. G.held_value .. ") return ")
    add_child(held_out, type_test(node.type, first, text(value.y, G.held_value), value.y), "", G.indent)
    put(held_out, " end)(")
    add_child(held_out, value, "", G.indent)
    put(held_out, ")")
    return held_out
  elseif #shapes == 1 then
    return type_test(node.type, first, value, line_of(node.value.last + 1), node.value)
  end
  local y = value.y
  local out = new(line_of(node.value.last + 1))
  local held = not ((value_node.kind == "Name"))
  if held then
    put(out, "(function(" .. G.held_value .. ") return ")
  end
  for i, shape in ipairs(shapes) do
    if i > 1 then
      put(out, " or ")
    end
    local operand: Output
    if held then
      operand = text(y, G.held_value)
    elseif i == 1 then
      operand = value
    else
      operand = Make.exp(node.value)
    end
    add_child(out, type_test(node.type, shape, operand, y, if not held then node.value else nil end), "", G.indent)
  end
  if held then
    put(out, " end)(")
    add_child(out, value, "", G.indent)
    put(out, ")")
  end
  return out
end

--- Writes `e` given `left`, the output of the expression [`left_of`] finds to its left. All pieces of `e` are written
--- before the indent is read, because a node is written after its children.
local function combine(e: Ast.Exp, left: Output): Output
  if (e.kind == "Binary") then
    local op = e.op
    -- `PRECEDENCE` holds every operator of [`Ast.BinaryOp`].
    local own = assert(PRECEDENCE[op], "a binary operator without a precedence")
    local out = new(line_of(e.left.last + 1))
    local right = Make.exp(e.right)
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
    local key = Make.exp(e.key)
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
      -- A record's function is not on the value. Call it on the record's table with the value first.
      local read = if RESERVED_FIELDS[e.name] == true then "[\"" .. e.name .. "\"]" else "." .. e.name end
      local out = new(line_of(e.object.first))
      put(out, table_of .. read .. "(")
      local object = e.object
      -- Like `f():m()`, a call passes only its first result as the receiver. Parentheses discard any extra results.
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

--- Returns whether `node` or any descendant outside a nested function is a `...`.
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

--- Writes an `if` expression as `c and a or b` when all its values are truthy. Each `then` becomes `and`, and each
--- `elseif` and `else` becomes `or`, on the keywords' lines. Any other `if` expression becomes an immediately called
--- function. This avoids `c and a or b` yielding `b` when `a` is false or nil, and limits each result to one value. A
--- statement that [`hoisted_if`] handles avoids the function, but only when the `if` expression is its sole value.
local function if_expression(node: Ast.IfExp): Output
  -- TODO: write an `if` expression in a call argument, field or index as an `if` statement too, once codegen has a
  -- purity analysis to confirm the arms do not change what comes before it.
  local arms = node.arms
  local plain = all_truthy(node)
  local written: mut {WrittenArm} = {}
  for _, arm in ipairs(arms) do
    local cond = Make.exp(arm.cond)
    local value = Make.exp(arm.value)
    if plain then
      guard(AND_PRECEDENCE, arm.cond, cond)
      guard(AND_PRECEDENCE, arm.value, value)
    end
    written[#written + 1] = { arm = arm, cond = cond, value = value }
  end
  local rest = Make.exp(node.else_value)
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

--- Returns `value` as an `if` expression if it cannot be written as `c and a or b`, or nil otherwise. Statements can
--- write such an expression as an `if` statement.
local function hoistable(value: Ast.Exp): Ast.IfExp?
  -- Parentheses around an `if` expression only limit it to one value, which it already is.
  local cur = Ast.peel(value)
  if cur.kind == "IfExp" and not all_truthy(cur) then
    return cur
  end
  return nil
end

--- Returns whether `name` is read or written anywhere under `node`, including inside nested functions. It ignores
--- shadowing, so it errs toward reporting `name` as present.
local function mentions(node: Ast.Node, name: string): boolean
  return Ast.any(node, function(cur: Ast.Node): boolean
    return cur.kind == "Name" and cur.text == name
  end)
end

--- Writes the `if` expression `node` as an `if` statement, with no function to create and call. Each arm wraps its
--- value in `head` and `tail` (`x = ` and nothing, or `return (` and `)`). Only the taken arm runs, and its result is
--- one value: `tail`'s parenthesis trims a call or `...` in a `return`, and assignment to a single name takes one. An
--- arm that is also an `if` expression of this kind becomes a nested `if` statement. Each keyword stays on its source
--- line.
local function hoisted_if(node: Ast.IfExp, head: string, tail: string): Output
  local out = new(line_of(node.first))
  --- Appends `child` after a space, or with no leading space if it is the first piece of the statement.
  local function piece(child: Output)
    local space = if #out.parts == 0 then "" else " " end
    add_child(out, child, space, G.indent)
  end
  --- Writes `value` as the arm's body after the keyword `word` at line `y`.
  local function arm_body(y: integer, word: string, value: Ast.Exp)
    local nested = hoistable(value)
    if nested ~= nil then
      piece(text(y, word))
      piece(hoisted_if(nested, head, tail))
    else
      piece(text(y, word .. " " .. head))
      add_child(out, Make.exp(value), "", G.indent)
      put(out, tail)
    end
  end
  for i, arm in ipairs(node.arms) do
    piece(text(line_of(arm.first - 1), if i == 1 then "if" else "elseif" end))
    piece(Make.exp(arm.cond))
    arm_body(line_of(arm.value.first - 1), "then", arm.value)
  end
  arm_body(line_of(node.else_value.first - 1), "else", node.else_value)
  piece(text(line_of(node.last), "end"))
  return out
end

--- Writes the `return` statement `s` as a `do` block so it ends its enclosing block as the `return` did. It binds up
--- to `returned.count` values to locals and checks them ([`lang.boundary_checks`]) before returning them. When
--- `hoisted` is present, it is the sole return value: an `if` expression whose arms assign to the local.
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
    add_child(out, Make.exp(e.inner), "", G.indent)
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
    local operand = Make.exp(e.operand)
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

--- Returns `out` (the read at `e`) wrapped in a call to `__fact` if the caller requested a check for this read.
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

function Make.exp(e: Ast.Exp): Output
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

--- Returns the text that closes a loop: `word`, preceded by the `::continue::` label that `continue` statements jump
--- to when `labelled` is true.
local function close_text(word: string, y: integer, labelled: boolean): Output
  return text(y, if labelled then "::continue:: " .. word else word end)
end

--- Returns whether `body` contains a `continue` for its own loop, ignoring any inside nested loops or functions.
local function continues(body: Ast.Block): boolean
  return Ast.any(body, function(cur: Ast.Node): boolean
    return cur.kind == "Continue"
  end, function(cur: Ast.Node): boolean
    return not ((cur.kind == "While") or (cur.kind == "Repeat") or (cur.kind == "ForNum") or (cur.kind == "ForIn") or
      (cur.kind == "FunctionLit") or (cur.kind == "LocalFunction") or (cur.kind == "Function") or (cur.kind == "Method"))
  end)
end

--- Writes a loop's body and closing. `body_of` gives the pieces between the opening and the close.
local function loop_body(body: Ast.Block): Output, boolean
  -- A `continue` of this loop, and a `return` that ends the body.
  local last = body.stats[#body.stats]
  local outer = G.guarded
  if last ~= nil and (last.kind == "Return") and continues(body) then
    G.guarded = last
  end
  G.loops[#G.loops + 1] = false
  local out = Make.block(body)
  -- The statements of the body leave `loops` as they found it, so the top is the entry pushed above.
  local labelled = table.remove(G.loops)
  assert(labelled ~= nil, "the loops of the body were not popped")
  G.guarded = outer
  return out, labelled
end

--- Returns whether the output of `s` ends in an expression, so a following `(` would continue it.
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
  elseif s.kind == "Enum" then
    -- An integer enum used as a value ends in a call ([`integer_enum_table`]); any other writes nothing.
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

function Make.block(b: Ast.Block): Output
  local out = new(line_of(b.first))
  local stats = b.stats
  local children: mut {WrittenStat} = {}
  for i, s in ipairs(stats) do
    children[i] = { stat = s, out = Make.stat(s) }
  end
  local space: string? = nil
  -- The last statement that produced output. A statement that writes nothing (a type, or an unused record or import)
  -- leaves the previous statement as the one a following `(` would continue.
  local written: Ast.Stat? = nil
  for i, child in ipairs(children) do
    add_child(out, child.out, space, G.indent)
    -- A statement gets a trailing `;` when the next begins with `(`, which would otherwise continue it. The two may
    -- share a source line yet span two Lua lines when the first statement's end is not written on its line (such as a
    -- type that writes nothing, or a `)` on its own line).
    if #child.out.parts > 0 then
      written = child.stat
    end
    local following = stats[i + 1]
    local ends = following ~= nil and written ~= nil and ends_in_expression(written) and
      G.tokens.text[base_of(following).first] == "("
    if ends then
      put(out, ";")
      space = " "
    else
      space = "; "
    end
  end
  return out
end

--- Returns the Lua table for the integer enum `node`, containing its members in declaration order and two functions.
--- `of` returns the member's own integer for a matching number (so a float such as `1.0` returns `1`), or nil. `name`
--- returns a member's name. Both read an integer-to-name table passed beside the members, so the table uses no global
--- except `math` for the least integer: `(function(t, names) ... return t end)({ A = 0 }, { [0] = "A" })`.
local function integer_enum_table(node: Ast.Enum): string
  local members: mut {string} = {}
  local names: mut {string} = {}
  for _, v in ipairs(node.values) do
    local n = v.number or 0
    -- Lua parses the decimal text of the least integer as a float, so write it using its Lua name.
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

--- Returns a Lua table literal for the nested records and integer enums of `members`, such as
--- `{ A = {}, B = { C = {} }, E = { X = 0 } }`.
local function record_table(members: {Ast.Member}, schemas: boolean): string
  local pieces: mut {string} = {}
  for _, m in ipairs(members) do
    if (m.kind == "Record") then
      pieces[#pieces + 1] = " " .. m.name.name .. " = " .. record_table(m.members, true)
    elseif (m.kind == "Enum") and m.numeric == true then
      pieces[#pieces + 1] = " " .. m.name.name .. " = " .. integer_enum_table(m)
    elseif schemas and (m.kind == "Alias") and (m.type.kind == "TypeName") and #m.type.path == 1 then
      -- For `type Notes = Notes` referencing a `local schema` in the file, the schema is also a value that the table
      -- holds.
      local var_id = G.scoped.resolved[m.type.id]
      if var_id ~= nil and G.schemas[var_id] == true then
        pieces[#pieces + 1] = " " .. m.name.name .. " = " .. m.type.path[1]
      end
    end
  end
  if #pieces == 0 then
    return "{}"
  end
  return "{" .. table.concat(pieces, ",") .. " }"
end

--- Refuses any class declared in `members`, regardless of nesting depth. Only a class in the file's own blocks has a
--- table to name.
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

--- Returns whether the program reads or assigns `name` as a value. A record used only in types is not written.
local function used_as_value(name: Ast.Binding): boolean
  local var = G.scoped.vars[name.id]
  return var ~= nil and (#var.reads > 0 or #var.writes > 0)
end

--- Returns the binding of the module that `record` extends.
local function extended_module(record: Ast.Record): Scopes.Var?
  local id = G.extended[record.id]
  return if id ~= nil then G.scoped.vars[id] else nil end
end

--- Writes a `local record` used as a value as `local R = {}`, holding its nested records. A record that extends a module
--- starts as a copy of the module's table, in which its own nested tables replace those of the same name.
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
  local written = if #node.typeparams > 0 then "{}" else record_table(node.members, true) end
  local came = extended_module(node)
  if came ~= nil then
    written = if written == "{}" then COPY .. "(" .. came.name .. ")" else
      "(function(c, own) for k, v in next, own do c[k] = v end return c end)(" .. COPY .. "(" .. came.name .. "), " ..
        written .. ")" end
  end
  add_child(out, text(y, written), " ")
  return out
end

--- Writes a `local enum E: integer` used as a value as `local E = { A = 0, ... }`. A string enum is a type only.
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

--- `local type T = require("m")` becomes `local T = require("m")` when `T` is read or written as a value. It is
--- erased when `T` is used only as a type. A file compiled alone also keeps the import of a name it does not use. A
--- build that serves every module (`G.served`) erases every `local type`.
local function import_statement(node: Ast.Import): Output
  local var = G.scoped.vars[node.name.id]
  local extended = false
  for _, id in pairs(G.extended) do
    extended = extended or id == node.name.id
  end
  if G.served and not extended and (var == nil or (#var.reads == 0 and #var.writes == 0)) then
    return new(1)
  end
  if var ~= nil and not extended and #var.reads == 0 and #var.writes == 0 and #var.type_uses > 0 then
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
    -- Writes `local x; if c then x = a else x = b end`. Declaring `x` before the arms would shadow an outer `x` they
    -- read, so any `x` in the arms keeps the function.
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
    -- A name has no subexpression to evaluate before the value, so the arms can assign to it directly.
    add_child(out, hoisted_if(hoisted, target.text .. " = ", ""))
    return out
  end
  -- The grammar of an assignment has a value.
  assert(only ~= nil, "an assignment without a value")
  local check = G.fields[s.id]
  if check ~= nil and line_of(s.last) == y then
    -- Everything stays on one line so no line numbers shift. Lua evaluates target objects and keys before the
    -- right-hand values, so bind them first in order (`__cosmic_o<n>`, and `__cosmic_k<n>` for a key). Next, bind the
    -- values to locals matching the target count, run the checks, and assign to the targets through the bound locals.
    put(out, "do")
    local names: mut {string} = {}
    local targets: mut {string} = {}
    for position, each in ipairs(s.targets) do
      local n = tostring(position)
      names[#names + 1] = G.hidden .. "f" .. n
      local object, key = G.hidden .. "o" .. n, G.hidden .. "k" .. n
      if (each.kind == "Field") then
        put(out, " local " .. object .. " =")
        add_child(out, Make.exp(each.object), " ")
        targets[#targets + 1] = object .. "[" .. string.format("%q", each.name) .. "]"
      elseif (each.kind == "Index") then
        put(out, " local " .. object .. ", " .. key .. " =")
        add_child(out, Make.exp(each.object), " ")
        put(out, ",")
        add_child(out, Make.exp(each.key), " ")
        targets[#targets + 1] = object .. "[" .. key .. "]"
      else
        -- A name: nothing to evaluate first.
        targets[#targets + 1] = (flatten(Make.exp(each)):gsub("^%s+", ""))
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
    add_child(piece, Make.exp(arm.cond), " ")
    put(piece, " then")
    add_child(piece, Make.block(arm.body), " ")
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
    add_child(piece, Make.block(else_body), " ")
    indent_out(ay, body_y)
    pieces[#pieces + 1] = piece
  end
  for i, piece in ipairs(pieces) do
    add_child(out, piece, if i > 1 then " " else nil end, if piece.y ~= y then G.indent else nil end)
  end
  add_child(out, text(line_of(s.last), "end"), " ", G.indent)
  return out
end

--- Appends `body` (starting at line `body_y`) and the closing `word` (at token `last`) to the loop header `out` at
--- line `y`.
local function loop_closed(out: Output, body: Ast.Block, y: integer, body_y: integer, word: string, last: integer): Output
  local inside, labelled = loop_body(body)
  add_child(out, inside, " ")
  indent_out(y, body_y)
  add_child(out, close_text(word, line_of(last), labelled), " ", G.indent)
  return out
end

local function while_statement(s: Ast.While): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "while")
  add_child(out, Make.exp(s.cond), " ")
  put(out, " do")
  return loop_closed(out, s.body, y, body_y, "end", s.last)
end

local function repeat_statement(s: Ast.Repeat): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  put(out, "repeat")
  local body, labelled = loop_body(s.body)
  add_child(out, body, " ")
  local cond = Make.exp(s.cond)
  indent_out(y, body_y)
  -- `until` goes on its own line, not the condition's last line, because a multiline condition (such as a function
  -- literal) follows it.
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
  add_child(out, Make.exp(s.from), " ")
  put(out, ",")
  add_child(out, Make.exp(s.to), " ")
  local step = s.step
  if step ~= nil then
    put(out, ",")
    add_child(out, Make.exp(step), " ")
  end
  put(out, " do")
  return loop_closed(out, s.body, y, body_y, "end", s.last)
end

--- `math.maxinteger`, which an array never reaches: the bound of a loop that ends at the first nil.
local LAST_INDEX <const> = "9223372036854775807"

--- Returns the array that the generic `for` `s` loops over in order, or nil if `s` loops over something else. This is
--- the single argument of a call to the global `ipairs` that binds one or two names.
local function looped_list(s: Ast.ForIn): Ast.Exp?
  local only = s.iterators[1]
  if #s.iterators ~= 1 or only == nil then
    return nil
  end
  -- A call that the caller wraps in a check stays a call.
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

--- Emits a loop over the array `items` as a numeric `for`:
--- `do local __cosmic_list = xs for i = 1, 9223372036854775807 do local x = __cosmic_list[i] if x == nil then break end ... end end`.
--- Unlike `ipairs`, this calls no C function per element. It reads what `ipairs` reads in the same order: indexing
--- honors `__index`, and the first nil ends the loop. It evaluates `items` once, before binding the loop names. Only
--- the error for a non-table value differs.
local function list_loop(s: Ast.ForIn, items: Ast.Exp): Output
  local y = line_of(s.first)
  local body_y = line_of(s.body.first)
  indent_in(y, body_y)
  local out = new(y)
  local held_list = G.hidden .. "list"
  put(out, "do local " .. held_list .. " =")
  add_child(out, Make.exp(items), " ")
  -- The grammar of a `for` has a name.
  local head = assert(s.vars[1], "a for statement without a name")
  local index, value = head.name, s.vars[2]
  put(out, " for " .. index .. " = 1, " .. LAST_INDEX .. " do")
  local read = held_list .. "[" .. index .. "]"
  if value ~= nil then
    put(out, " local " .. value.name .. " = " .. read)
    read = value.name
  end
  put(out, " if " .. read .. " == nil then break end")
  return loop_closed(out, s.body, y, body_y, "end end", s.last)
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
  return loop_closed(out, s.body, y, body_y, "end", s.last)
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
  add_child(out, Make.block(body), " ")
  indent_out(y, line_of(body.first))
  add_child(out, text(line_of(body.close), "end"), " ", G.indent)
  G.loops = outer
  return out
end

--- Emits a `class` as its table followed by each method. The table holds the methods and serves as the metatable of
--- the class's values: `__index` is the table itself, and any method named `__close`, `__gc`, `__tostring`, `__lt` or
--- `__le` becomes that metamethod.
local function class_statement(s: Ast.Class): Output
  local name = s.name.name
  local y = line_of(s.first)
  local out = new(y)
  put(out, "local")
  add_child(out, text(line_of(s.name.first), name), " ")
  put(out, " =")
  if s.schema ~= nil then
    G.schemas[s.name.id] = true
    -- `local schema Name [[DDL]]` is a [`Sqlite.Schema`] written as a table of its DDL. The checker has read the DDL,
    -- so loading requires no module and runs no database. A module in the boot's seed may therefore declare one. The
    -- first open or hold of the schema reads its tables.
    local at = s.name.last + 1
    put(out, " { ddl = ")
    local value = s.schema_value
    if value ~= nil then
      add_child(out, Make.exp(value))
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

function Make.stat(s: Ast.Stat): Output
  local first = base_of(s).first
  if (s.kind == "Local") then
    return local_statement(s)
  elseif (s.kind == "Assign") then
    return assign_statement(s)
  elseif (s.kind == "CallStat") then
    return Make.exp(s.call)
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
      -- `function R.goto()` is not valid Lua 5.5.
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
    add_child(out, Make.block(s.body), " ")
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
  return { classes = classes, types = lowered.types, spreads = checked.spreads, map_spreads = checked.map_spreads, extended = lowered.extended, tags = checked.tags }
end

--- Loads `inputs` into the generator state, using defaults for omitted fields.
local function take(inputs: Codegen.Inputs)
  G.truthy, G.served = inputs.truthy or Truthy.never_false, inputs.served == true
  G.classes, G.types, G.tags = inputs.classes or {}, inputs.types or {}, inputs.tags or {}
  G.wraps, G.checks = inputs.wraps or {}, inputs.checks or {}
  G.returns, G.fields = inputs.returns or {}, inputs.fields or {}
  G.spreads, G.receivers = inputs.spreads or {}, inputs.receivers or {}
  G.map_spreads, G.extended = inputs.map_spreads or {}, inputs.extended or {}
end

function Codegen.generate(chunk: Ast.Chunk, scoped: Scopes.Scoped, inputs?: Codegen.Inputs): Codegen.Generated
  take(inputs or {})
  G.tokens, G.scoped = chunk.tokens, scoped
  G.hidden = Scopes.unused_name(scoped, "__cosmic_")
  G.held_value = Scopes.unused_name(scoped, "__v")
  G.guarded = nil
  G.indent, G.saved, G.errors, G.loops, G.schemas = 0, {}, {}, {}, {}
  local out = Make.block(chunk.body)
  local whole = new(1)
  add_child(whole, out)
  local written = (flatten(whole):gsub(" *\n", "\n"))
  if next(G.wraps) ~= nil then
    -- Prepend on the first line so no line numbers shift. A chunk with wraps defines the global that the wraps call
    -- if it is missing, so the chunk runs in a process where nothing else defined it.
    written = "if not __fact then __fact = function(v) return v end end " .. written
  end
  local errors = G.errors
  G.tokens, G.saved, G.errors, G.loops, G.schemas = NO_TOKENS, {}, {}, {}, {}
  take({})
  return { text = written, errors = errors }
end

return Codegen
