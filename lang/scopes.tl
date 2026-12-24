--- The scope builder of the new checker's grammar: it walks the tree
--- [`lang.parser`] builds and says, for every name that refers to something,
--- which [`Binding`](lang.ast) it refers to, and what the program does to each
--- binding: read it, assign it, capture it in a function.
---
--- [`Scopes.build`] sets `binding` on each [`Name`](lang.ast) it resolves, and
--- returns a [`Scoped`]: a [`Var`] for each binding, by the id of the
--- [`Binding`](lang.ast) node; `resolved`, which maps the id of each [`Name`](lang.ast),
--- [`TypeName`](lang.ast) and [`Narrows`](lang.ast) to the id of its [`Var`]; the
--- globals the program uses; and the [`Error`]s, each with a code, a place and
--- a fix written against the program's own names.
---
--- Scoping is Lua 5.5's. A local is visible from the statement after its
--- declaration, so the value of `local x = x` is the outer `x`. A `local
--- function`, a record, a class and the other type declarations see their own
--- name. A parameter is visible in the whole body, the control variables of a
--- `for` in its body, and the locals of a
--- `repeat` body in its `until`. Type parameters are visible in the
--- declaration or function that declares them.
---
--- A name has one namespace, as in the fork. A [`Space`] says what a binding
--- is for: a variable is a value, an enum, an alias, an interface and a type
--- parameter are types, and a record, a class and an imported module are both.
--- A name that meets the wrong space is the error `not_a_value` or `not_a_type`.
--- A local is the head of a type path only if it holds a module
--- (`local Stream = require("cosmic.stream")`, then [`Stream.Reader`]).
---
--- A name that resolves to no binding is a global. The program's globals are
--- the ones a declaration file declares ([`Scopes.declared`]), which the caller
--- passes in. A global use that the declared names do not hold is the error
--- `unknown_variable` or [`unknown_type`]; the type names `integer`, `number`,
--- `string`, `boolean`, `any`, `thread` and `never` need no declaration
--- ([`Scopes.primitives`]).
---
--- What each [`Var`] records is what the rules of the checker read:
--- that a local is assigned after its declaration
--- (`writes`), that a function reads it from outside (`captures`) and, for each
--- such function, whether an assignment may run after that function is made
--- ([`Capture.after`]), which a test inside the function must know before it
--- narrows the local ("narrowing only what nothing else can change"). A write
--- from inside another function is allowed and recorded as [`Var.closure_assigned`]: the
--- checker never narrows a local any function assigns, wherever the function is
--- made, so the write cannot invalidate a test. A declaration whose name is already visible, in an
--- enclosing scope, the same scope or the declared globals, is the error
--- `shadows`, as the fork's `redeclaration` warning is, with the same
--- exceptions: a name that begins with `_`, `self`, a nested type declaration
--- and `local x = x`, which copies the outer value ([`Var.copies`]).
---
--- A chain that leans left (`a + b + c`, `a.b.c`, `f()()`, `e is T`) is walked
--- without recursion, so one of any length is walked. What nests (blocks,
--- parentheses, unary operators, types, function literals and the right
--- operand of `..` and `^`) recurses as deep as the parser lets it (200).
--- The builder keeps its state in a table of its own, so it is not re-entrant.

local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local NearNames = require("lang.near_names")
local SyntaxCodes = require("lang.syntax_codes")

local record Scopes
  --- What introduced a binding.
  enum Kind
    "local"
    "function"
    "param"
    "loop"
    "typeparam"
    "record"
    "interface"
    "class"
    "enum"
    "integer_enum"
    "alias"
    "import"
  end

  --- What a binding names: a `value`, a `type` or `both`.
  enum Space
    "value"
    "type"
    "both"
  end

  --- What an error is, so that a reader does not parse its `msg`: one of [`SyntaxCodes.ScopesCode`], whose rows say the
  --- rule, why it holds and the fix.
  type Code = SyntaxCodes.ScopesCode

  --- A place of a token or a run of tokens.
  type Place = Lexer.Place

  --- An error, with the places of [`lang.parser`]'s: `y`, `x`, `offset` and
  --- `length` place the name at fault.
  record Error
    filename: string
    code: Code
    --- What is wrong, in one line.
    msg: string
    --- How to put it right, written against the program's own names.
    fix: string
    y: integer
    x: integer
    offset: integer
    length: integer
    --- The second place the error involves: the declaration a name shadows
    --- or a function assigns, nil where it is a declared global.
    other?: Place
  end

  --- A global a declaration file declares.
  record Global
    space: Space
    --- Declared `<const>`: a program cannot assign it.
    const: boolean
  end

  --- A function that reads a local declared outside it.
  record Capture
    --- The id of the function ([`Ast.Fn`](lang.ast) or [`Ast.Method`](lang.ast))
    --- that holds the reads and is made by the code that declares the local: the
    --- outermost function nested in the declaring one, when a read is in a function
    --- inside it.
    fn: integer
    --- The ids of the names in it that read the local.
    uses: {integer}
    --- Whether an assignment to the local may run after the function is made:
    --- one that follows it in the source, one in the same statement, or one in a
    --- loop that holds both and is inside the local's scope.
    after: boolean
  end

  --- A binding, and what the program does with it.
  record Var
    --- The id of its [`Binding`](lang.ast) node. The implicit `self` of the refused form `function R:m()`
    --- has the id of that [`Function`](lang.ast) statement.
    id: integer
    name: string
    kind: Kind
    space: Space
    attr?: Ast.Attr
    --- Whether it is declared with `global`: the globals of a declaration file.
    exported: boolean
    --- Whether the chunk's own scope holds it.
    top: boolean
    --- The index of the token of its name, in [`Ast.Chunk.tokens`](lang.ast).
    declared: integer
    --- The first and last token it is visible at. A local is visible from the
    --- token after its statement; a function, a type, a parameter and a loop
    --- variable from their own name.
    from: integer
    to: integer
    --- The id of the function that declares it, 1 for the chunk, and how many
    --- functions deep that is (1 for the chunk).
    owner: integer
    depth: integer
    --- The id of the innermost loop of its function that it is declared inside, 0 for none.
    loop: integer
    --- For `local m = require("module")`, the module; "" for any other binding.
    module: string
    --- For `local x = a.b`, the text `a.b`: what `local type x = a.b` would name.
    alias?: string
    --- For `local x = x`, the id of the [`Var`] whose value it copies. Nil
    --- where the right side is a global.
    copies?: integer
    --- A loop's control variable, a `<const>` and a `<close>` are read-only.
    readonly: boolean
    --- The ids of the names that read it, that assign it, and of the type
    --- names whose head it is, in source order.
    reads: {integer}
    writes: {integer}
    type_uses: {integer}
    --- Whether anything assigns it after its declaration: `#writes > 0`.
    assigned: boolean
    --- Whether a function other than the one that declares it assigns it, wherever in its scope that function is
    --- made. Known when the build ends, before the checker's first test: the checker never narrows such a local,
    --- because a function suspended between a test and a use may run an assignment.
    mut closure_assigned: boolean
    --- The functions that read it from outside, in source order.
    captures: {Capture}
    --- Whether it is a type declared in the body of another type, named through it (`Outer.Inner`).
    nested: boolean
    --- For `local function f`, the id of the [`Ast.Fn`](lang.ast) it binds: the reads inside it are the function's own
    --- (a recursive call), which [`lang.warnings`] does not count as use.
    fn?: integer
  end

  --- What [`Scopes.build`] returns.
  record Scoped
    --- Every binding, by the id of its [`Binding`](lang.ast) node.
    vars: {integer: Var}
    --- Every binding, in the order the walk declared them.
    list: {Var}
    --- The id of each name, type name and narrowing return that resolved to a
    --- binding, to the id of the [`Var`].
    resolved: {integer: integer}
    --- For each global the program uses, the ids of the names and type names
    --- that use it, in source order; the names that are assigned are also in `global_writes`.
    globals: {string: {integer}}
    global_writes: {string: {integer}}
    --- Every error, in source order.
    errors: {Error}
    --- The functions that return a value, past a lone call, and declare no return list, by the id of each one's [`Ast.Fn`](lang.ast) or
    --- method, and by the id of the binding of a local one; and the name of each such member of a declaration. What a call
    --- of one answers is not known, and the missing list is the one mistake to tell.
    unlisted: {integer: boolean}
    unlisted_members: {string: boolean}
  end

  --- Resolves the names of `chunk`, which is the parse of a source named
  --- `name`, against the globals `declared`: sets `binding` on each [`Name`](lang.ast)
  --- that refers to a binding (and clears it on one that does not) and returns the
  --- facts. The chunk must be numbered, as [`lang.parser`] returns it. It never raises. With no globals, a caller reads
  --- no error of an unknown name (`print` is one), so none names the nearest name.
  build: function(chunk: Ast.Chunk, name: string, declared: {string: Global}): Scoped

  --- The globals a declaration file declares: its `global` declarations,
  --- including those in a `do` block.
  declared: function(chunk: Ast.Chunk): {string: Global}

  --- The bindings visible at the token `at` (an index of [`Ast.Chunk.tokens`](lang.ast)),
  --- by name: the innermost of each, as Lua reads it there. It looks at every binding, so it
  --- costs the number of bindings; ask it for a few places, not for every token.
  in_scope: function(scoped: Scoped, at: integer): {string: Var}

  --- `name`, or where a name the program declares or a global it uses begins with it, `name` with as many `_` after it as
  --- make it longer than any that does: a variable a generator writes under it, or under it with more after it, hides none
  --- of the program's.
  unused_name: function(scoped: Scoped, name: string): string

  --- The type names a program may use with no declaration.
  primitives: {string: boolean}

  --- The primitives that are bounds of a type parameter, `Ordered`, `Numeric`, `Key` and `Some`. A declaration may take one
  --- of their names, and where it is in scope the name is the declaration's.
  bounds: {string: boolean}

  --- Every [`Code`], in the order of its rows: the codes of [`SyntaxCodes.scopes`].
  codes: {Code}
end

Scopes.primitives = {
  any = true, boolean = true, integer = true, never = true, number = true, string = true, thread = true,
  Ordered = true, Numeric = true, Key = true, Some = true,
}

Scopes.bounds = { Ordered = true, Numeric = true, Key = true, Some = true }

-- A function being walked.
local record Frame
  id: integer
  --- The innermost loop of this function the walk is in, 0 for none.
  loop: integer
end

-- A name that no binding or declared global holds, whose error is made at the end so
-- that it can say the name is declared later.
local record Unknown
  token: integer
  name: string
  --- "variable", "assigned" or "type".
  what: string
  --- The nearest name there is, and the place of its declaration, "" where it is a declared global.
  guess: string
  guess_at: Scopes.Place?
  --- For a type, the nested types of its name whose outermost declaration is the binding of that name the use sees.
  nested?: {Nested}
end

-- A type declared inside another, which a name outside it reaches only qualified.
local record Nested
  --- The name written in full from the scope around the outermost declaration: `Tree.Node`.
  qualified: string
  token: integer
  --- The outermost declaration, which the qualified name reaches only where it is visible.
  outer: Scopes.Var
end

-- A type name that no declaration holds yet, waiting for the scope it is in to end.
local record Pending
  node: Ast.TypeName
  name: string
  --- The innermost scope that has not ended where it may be declared.
  depth: integer
  --- The nested types of its name settled so far, by the scopes that ended around it, and those of them it reaches.
  settled: mut {Nested: boolean}
  reached: mut {Nested}
end

local record State
  mut tokens: Lexer.Tokens
  mut filename: string
  mut declared: {string: Scopes.Global}
  --- For each name, its bindings in scope, the innermost last.
  mut visible: mut {string: {Scopes.Var}}
  --- The names declared in the open scopes, innermost last; `marks` holds how
  --- many there were when each scope opened and `ends` the token it ends at.
  mut names: mut {string}
  mut marks: mut {integer}
  mut ends: mut {integer}
  mut frames: mut {Frame}
  --- The loop a loop is inside and how deep it is, by the id of its node.
  mut loop_parent: mut {integer: integer}
  mut loop_level: mut {integer: integer}
  mut vars: mut {integer: Scopes.Var}
  mut list: mut {Scopes.Var}
  mut resolved: mut {integer: integer}
  mut globals: {string: {integer}}
  mut global_writes: {string: {integer}}
  mut errors: mut {Scopes.Error}
  mut unlisted: mut {integer: boolean}
  mut unlisted_members: mut {string: boolean}
  --- Whether a `return` of the function being walked gives a value.
  mut returning: boolean
  mut unknown: mut {Unknown}
  --- How many nearest-name searches have been made; they stop at `GUESSES`, where a run with no globals begins.
  mut guessed: integer
  --- The names of the parameters a narrowing return may name, with the id of the binding, 0 for a function type's.
  mut params: {string: integer}?
  --- Where the assignment being walked ends.
  mut assign_end: integer
  --- When each variable was assigned: the token its statement ends at, and the loop.
  mut write_end: mut {Scopes.Var: {integer}}
  mut write_loop: mut {Scopes.Var: {integer}}
  --- The variables with a capture, to settle at the end.
  mut captured: mut {Scopes.Var}
  --- Where each function ends, and the loop of the function around it that it is made inside.
  mut made: mut {integer: integer}
  mut entry_of: mut {integer: integer}
  --- The nodes of an expression whose left side is being walked down: `top` of them, so a nested walk pushes after them.
  mut spine: mut {Ast.Exp}
  mut top: integer
  --- The sorted names of the declared globals, when a search wants them.
  mut global_names: {string}?
  --- The `local function` whose type parameters and parameters are being declared: they do not shadow its name.
  mut own: Scopes.Var?
  --- The deepest scope a type name may wait in: a function's signature waits outside the function.
  mut floor: integer
  --- Whether a type name met now may be declared later in an enclosing scope: it is inside a
  --- function's signature, a type declaration or a function type.
  mut defer: boolean
  --- The type names met so far that no declaration holds, to look for in the scope that ends.
  mut pending: mut {Pending}
  --- The type declarations being walked, outermost first, and the binding of the outermost.
  mut enclosing: mut {string}
  mut enclosing_var: Scopes.Var?
  --- The nested types of each name, in the order they are declared.
  mut nested_types: mut {string: mut {Nested}}
end

-- The most nearest-name searches a run makes: a run of many unknown names does not cost a scan of the scope for each.
local GUESSES <const> = 50

local NO_TOKENS <const>: Lexer.Tokens = Lexer.lex("", "").tokens

local S: State = { -- checked: literal_missing
  tokens = NO_TOKENS, filename = "", declared = {}, visible = {}, names = {}, marks = {}, ends = {}, frames = {},
  loop_parent = {}, loop_level = {}, vars = {}, list = {}, resolved = {}, globals = {}, global_writes = {},
  errors = {}, unlisted = {}, unlisted_members = {}, returning = false, unknown = {}, guessed = 0, assign_end = 0, write_end = {}, write_loop = {}, captured = {},
  made = {}, entry_of = {}, spine = {}, top = 0, defer = false, pending = {}, own = nil, floor = math.maxinteger,
  enclosing = {}, nested_types = {},
}

local base_of <const> = Ast.base

local function reset(tokens: Lexer.Tokens, name: string, declared: {string: Scopes.Global})
  S.tokens, S.filename, S.declared = tokens, name, declared
  S.visible, S.names, S.marks, S.ends, S.frames = {}, {}, {}, {}, {}
  S.loop_parent, S.loop_level = {}, {}
  S.vars, S.list, S.resolved, S.globals, S.global_writes = {}, {}, {}, {}, {}
  S.errors, S.unknown, S.guessed, S.params, S.assign_end = {}, {}, 0, nil, 0
  S.unlisted, S.unlisted_members, S.returning = {}, {}, false
  S.write_end, S.write_loop, S.captured, S.made, S.entry_of = {}, {}, {}, {}, {}
  S.spine, S.top, S.global_names, S.defer, S.pending, S.own = {}, 0, nil, false, {}, nil
  S.floor = math.maxinteger
  S.enclosing, S.enclosing_var, S.nested_types = {}, nil, {}
end

local function quoted(name: string): string
  return "`" .. name .. "`"
end

local function place_of(token: integer): Scopes.Place
  return Lexer.place(S.tokens, token)
end

local function shown(token: integer): string
  return tostring(Lexer.y(S.tokens, token)) .. ":" .. tostring(Lexer.x(S.tokens, token))
end

local function report(code: Scopes.Code, token: integer, msg: string, fix: string, other?: Scopes.Place)
  local at = place_of(token)
  table.insert(S.errors, {
    filename = S.filename, code = code, msg = msg, fix = fix, y = at.y, x = at.x, offset = at.offset, length = at.length,
    other = other,
  })
end

-- Scopes -------------------------------------------------------------------

-- Opens a scope that ends at the token `last`.
local function open(last: integer)
  S.marks[#S.marks + 1] = #S.names
  S.ends[#S.ends + 1] = last
end

local resolve_pending: function(depth: integer)

local function close() -- checked: not_assigned
  local mark = S.marks[#S.marks]
  if #S.pending > 0 then
    resolve_pending(#S.marks)
  end
  local names, visible = S.names, S.visible
  for i = #names, mark + 1, -1 do -- checked: nil_not_allowed
    local stack = visible[names[i]] -- checked: index_may_be_nil
    stack[#stack] = nil -- checked: nil_not_allowed*3, view_written
    names[#names] = nil
  end
  S.marks[#S.marks] = nil
  S.ends[#S.ends] = nil
end

local function frame(): Frame
  return S.frames[#S.frames] -- checked: index_may_be_nil
end

local function push_frame(id: integer, last: integer)
  local current = S.frames[#S.frames]
  local entry = current ~= nil and current.loop or 0 -- checked: and_ternary
  S.frames[#S.frames + 1] = { id = id, loop = 0 }
  S.made[id] = last
  S.entry_of[id] = entry
end

local function pop_frame()
  S.frames[#S.frames] = nil
end

-- Enters the loop `id`, whose node is `id`.
local function enter_loop(id: integer)
  local f = frame()
  S.loop_parent[id] = f.loop
  S.loop_level[id] = (S.loop_level[f.loop] or 0) + 1
  f.loop = id -- checked: field_fixed
end

local function leave_loop(id: integer)
  frame().loop = S.loop_parent[id] -- checked: field_fixed, index_may_be_nil
end

local function lookup(name: string): Scopes.Var?
  local stack = S.visible[name]
  if stack == nil then
    return nil
  end
  return stack[#stack]
end

-- Whether `other` is near enough to `name` to be what was meant.
local function near(name: string, other: string, limit: integer): integer
  if other == name then
    return limit + 1
  end
  local d = NearNames.distance(name, other, limit)
  if d > limit and other:lower() == name:lower() then
    return 1
  end
  return d
end

-- Whether a binding of `space` can stand where a type (`types`) or a value goes.
local function fits(space: Scopes.Space, types: boolean): boolean
  if types then
    return space ~= "value"
  end
  return space ~= "type"
end

-- The sorted names of the declared globals and the primitives.
local function global_names(): {string}
  local held = S.global_names
  if held ~= nil then
    return held
  end
  local made: mut {string} = {}
  for each in pairs(S.declared) do
    made[#made + 1] = each
  end
  for primitive in pairs(Scopes.primitives) do
    made[#made + 1] = primitive
  end
  table.sort(made)
  S.global_names = made
  return made
end

-- The name nearest to `name` among those in scope, the declared globals and, for a type, the
-- primitives, with the place it is declared (nil for a global or a primitive); "" where
-- none is near.
local function nearest(name: string, types: boolean): string, Scopes.Place?
  if S.guessed >= GUESSES then
    return "", nil
  end
  S.guessed = S.guessed + 1
  local limit = NearNames.allowed(name)
  local best, best_distance = "", limit + 1
  local best_at: Scopes.Place? = nil
  local seen: mut {string: boolean} = {}
  for i = #S.names, 1, -1 do
    local other = S.names[i]
    if seen[other] ~= true then -- checked: nil_not_allowed
      seen[other] = true -- checked: nil_not_allowed
      local v = lookup(other) -- checked: nil_not_allowed
      if v ~= nil and (fits(v.space, types) or (types and v.kind == "local")) then
        local d = near(name, other, limit) -- checked: nil_not_allowed
        if d < best_distance then
          best, best_distance, best_at = other, d, place_of(v.declared) -- checked: nil_not_allowed
        end
      end
    end
  end
  local globals = global_names()
  for _, other in ipairs(globals) do
    local declared = S.declared[other]
    local space: Scopes.Space = declared ~= nil and declared.space or "type" -- checked: and_ternary
    if seen[other] ~= true and fits(space, types) then
      local d = near(name, other, limit)
      if d < best_distance then
        best, best_distance, best_at = other, d, nil
      end
    end
  end
  return best, best_at
end

-- Declarations ---------------------------------------------------------------

local SPACES <const>: {Scopes.Kind: Scopes.Space} = {
  ["local"] = "value", ["function"] = "value", param = "value", loop = "value",
  typeparam = "type", record = "both", interface = "type", class = "both", enum = "type", integer_enum = "both",
  alias = "type", import = "both",
}

--- What to write for a global of Lua 5.1 that the language has under another name or not at all.
local LUA_51 <const>: {string: string} = {
  unpack = "write `table.unpack(list)`, which gives the values of a list",
  loadstring = "write `load(text)`, which compiles a chunk of text",
  setfenv = "give a chunk its globals as the last argument of `load(text, name, \"t\", globals)`: those of a function cannot be " ..
    "changed",
  getfenv = "keep the table a chunk was given as its globals (`load(text, name, \"t\", globals)`): those of a function cannot " ..
    "be read",
}

local KIND_WORDS <const>: {Scopes.Kind: string} = {
  ["local"] = "variable", ["function"] = "function", param = "parameter", loop = "loop variable",
  typeparam = "type parameter", record = "record", interface = "interface",
  class = "class", enum = "enum", integer_enum = "integer enum", alias = "type", import = "imported module",
}

-- The kinds of binding that declare a type.
local TYPE_KINDS <const>: {Scopes.Kind: boolean} = {
  typeparam = true, record = true, interface = true, class = true, enum = true, integer_enum = true, alias = true,
  import = true,
}

-- `word` with its indefinite article.
local function with_article(word: string): string
  local first = word:sub(1, 1)
  return if (first == "a" or first == "e" or first == "i" or first == "o") then "an " .. word else "a " .. word end
end

-- The error for a declaration of `name` that hides `prior`, or a declared global where there is none.
local function shadowed(token: integer, name: string, kind: Scopes.Kind, prior: Scopes.Var?)
  local word = KIND_WORDS[kind]
  if prior == nil then
    local declared = S.declared[name]
    local what = if declared ~= nil and declared.space == "type" then "type" else "global" end
    report("shadows", token, word .. " " .. quoted(name) .. " shadows the " .. what .. " " .. quoted(name), -- checked: nil_not_allowed
      "rename it: it would hide the declared " .. what .. " " .. quoted(name) .. " for the rest of its scope. " ..
        "To keep the " .. what .. " under its name in a local, write `local " .. name .. " = " .. name .. "`")
    return
  end
  local msg = word .. " " .. quoted(name) .. " shadows the " .. KIND_WORDS[prior.kind] .. " " .. quoted(name) .. -- checked: nil_not_allowed*2
    " declared at " .. shown(prior.declared)
  local assignable = kind == "local" and not prior.readonly and prior.depth == #S.frames and
    (prior.kind == "local" or prior.kind == "param")
  local fix: string
  if kind == "typeparam" then
    fix = "rename the type parameter: it hides the " .. KIND_WORDS[prior.kind] .. " " .. quoted(name) .. -- checked: nil_not_allowed
      " in scope here"
  elseif assignable then
    fix = "to change the existing " .. quoted(name) .. " write `" .. name .. " = ...` without `local`; " ..
      "to keep both, rename the new one"
  else
    fix = "rename the new " .. quoted(name) .. " (the old one is declared at " .. shown(prior.declared) ..
      " and stays visible if this one has another name)"
  end
  report("shadows", token, msg, fix, place_of(prior.declared))
end

-- Whether a declaration of `name` hides a global: a type that is declared (`thread`) is hidden by no value.
local function hides_global(name: string, kind: Scopes.Kind): boolean
  local declared = S.declared[name]
  return declared ~= nil and (declared.space ~= "type" or SPACES[kind] ~= "value")
end

-- Declares `binding` as a `kind` of `space`, visible from the token `from` to
-- the end of the open scope. `check` is whether it can shadow, `copy` the name it
-- copies in `local x = x`.
local function declare(binding: Ast.Binding, kind: Scopes.Kind, from: integer, check: boolean,
                       copy: Ast.Name?, is_global: boolean): Scopes.Var
  local name = binding.name
  local token = binding.first
  local f = frame()
  local prior = lookup(name)
  if prior ~= nil and prior == S.own then
    -- The parameters of `local function f` are declared before `f`: they shadow what `f` hid.
    local stack = S.visible[name]
    prior = stack[#stack - 1] -- checked: nil_not_allowed*2
  end
  local primitive = not is_global and TYPE_KINDS[kind] == true and Scopes.primitives[name] == true
  if primitive and Scopes.bounds[name] ~= true then
    report("primitive_type_name", token, quoted(name) .. " is a primitive type, so " .. with_article(KIND_WORDS[kind]) .. -- checked: index_may_be_nil
        " of that name could never be named",
      "rename the " .. KIND_WORDS[kind] .. ", for example to `" .. name:sub(1, 1):upper() .. name:sub(2) .. -- checked: nil_not_allowed
        "`: in a type, `" .. name .. "` always means the primitive")
  elseif name == "_ENV" then
    report("env_reserved", token, "`_ENV` is reserved and cannot be declared",
      "choose another name for the " .. KIND_WORDS[kind]) -- checked: nil_not_allowed
  elseif check and not is_global and copy == nil and name:sub(1, 1) ~= "_" and name ~= "self" and
      (prior ~= nil or hides_global(name, kind)) then
    shadowed(token, name, kind, prior)
  end
  local attr = binding.attr
  local space = SPACES[kind]
  local top = #S.frames == 1 and #S.marks == 1
  local v: Scopes.Var = {
    id = binding.id, name = name, kind = kind, space = space, attr = attr, exported = is_global, top = top, -- checked: nil_not_allowed
    declared = token, from = from, to = math.max(from, assert(S.ends[#S.ends])), owner = f.id, depth = #S.frames,
    loop = f.loop,
    module = "", readonly = attr ~= nil, reads = {}, writes = {}, type_uses = {},
    assigned = false, closure_assigned = false, captures = {}, nested = false,
  }
  if copy ~= nil then
    local copied = copy.binding
    if copied ~= nil then
      v.copies = copied -- checked: field_fixed
    end
  end
  -- A binding with no name is one the parser refused and reported.
  if name == "" then
    return v
  end
  S.vars[v.id] = v
  S.list[#S.list + 1] = v
  local stack = S.visible[name]
  if stack == nil then
    stack = {}
    S.visible[name] = stack
  end
  stack[#stack + 1] = v -- checked: view_written
  S.names[#S.names + 1] = name
  return v
end

-- Uses ------------------------------------------------------------------------

local function add_global(table_of: mut {string: {integer}}, name: string, id: integer)
  local held = table_of[name]
  if held == nil then
    held = {}
    table_of[name] = held
  end
  held[#held + 1] = id -- checked: view_written
end

-- A read of the value `name`, or an assignment to it (`write`).
local function use_name(n: Ast.Name, write: boolean)
  local name = n.text
  local id = n.id
  local token = n.first
  local v = lookup(name)
  if v == nil then
    n.binding = nil
    local declared = S.declared[name]
    if declared == nil then
      local guess, at = nearest(name, false)
      S.unknown[#S.unknown + 1] = {
        token = token, name = name, what = if write then "assigned" else "variable" end, guess = guess, guess_at = at,
      }
    elseif declared.space == "type" then
      report("not_a_value", token, quoted(name) .. " is a type declared by a declaration file and has no value",
        "write it where a type goes; a value of that type is a variable or a parameter")
    elseif write and declared.const then
      report("const_assigned", token, "the global " .. quoted(name) .. " is declared `<const>` and cannot be assigned",
        "keep the new value in a local of your own: `local " .. name .. "_new = ...`")
    end
    add_global(S.globals, name, id) -- checked: view_as_mut
    if write then
      add_global(S.global_writes, name, id) -- checked: view_as_mut
    end
    if name == "_ENV" and write then
      report("env_reserved", token, "`_ENV` is reserved and cannot be assigned", "assign a local of another name")
    end
    return
  end
  n.binding = v.id
  S.resolved[id] = v.id
  if v.space == "type" then
    report("not_a_value", token, quoted(name) .. " is " .. with_article(KIND_WORDS[v.kind]) .. ", a type, and has no value", -- checked: index_may_be_nil
      "write " .. quoted(name) .. " where a type goes (`x: " .. name .. "`) and a variable or a literal where a value goes",
      place_of(v.declared))
  end
  local f = frame()
  local depth = #S.frames
  if write then
    local writes = v.writes
    writes[#writes + 1] = id -- checked: view_written
    v.assigned = true -- checked: field_fixed
    if v.readonly then
      local why: string
      local fix: string
      if v.kind == "loop" then
        why = "the control variable " .. quoted(name) .. " of a `for` is read-only in Lua 5.5"
        fix = "copy it to a local and change that: `local " .. name .. "_copy = " .. name .. "` in the loop body"
      elseif v.attr == "close" then
        why = quoted(name) .. " is declared `<close>` and cannot be assigned"
        fix = "keep the changing value in another local; a `<close>` variable holds one value until its scope ends"
      else
        why = quoted(name) .. " is declared `<const>` and cannot be assigned"
        fix = "declare it without `<const>` (`local " .. name .. " = ...`) if it changes, or assign a new local"
      end
      report("const_assigned", token, why, fix, place_of(v.declared))
    elseif v.depth < depth and not v.exported then
      -- The write runs whenever the function does, which no position in the source bounds: it is left out of
      -- `write_end` and `write_loop` (they return [`Capture.after`], which only a narrowed local needs), and the
      -- local is marked so that the checker never narrows it.
      v.closure_assigned = true
    else
      local ends, loops = S.write_end[v], S.write_loop[v]
      if ends == nil or loops == nil then
        ends, loops = {}, {}
        S.write_end[v], S.write_loop[v] = ends, loops
      end
      ends[#ends + 1] = S.assign_end -- checked: view_written
      loops[#loops + 1] = f.loop -- checked: view_written
    end
    if name == "_ENV" then
      report("env_reserved", token, "`_ENV` is reserved and cannot be assigned", "assign a local of another name")
    end
    return
  end
  local reads = v.reads
  reads[#reads + 1] = id -- checked: view_written
  if v.depth < depth and not v.exported then
    local inside = S.frames[v.depth + 1]
    local captures = v.captures
    local last = captures[#captures]
    if last == nil or last.fn ~= inside.id then -- checked: nil_not_allowed
      last = { fn = inside.id, uses = {}, after = false } -- checked: nil_not_allowed
      captures[#captures + 1] = last -- checked: view_written
      if #captures == 1 then
        S.captured[#S.captured + 1] = v
      end
    end
    last.uses[#last.uses + 1] = id -- checked: view_written
  end
end

-- Records that `t` names the binding `v`.
local function type_use(t: Ast.TypeName, v: Scopes.Var)
  S.resolved[t.id] = v.id
  local uses = v.type_uses
  uses[#uses + 1] = t.id -- checked: view_written
  if v.space == "value" and (v.kind ~= "local" or v.module == "") then
    local head = v.name
    local alias = v.alias
    local fix = "write a type here: declare it with `local record " .. head .. " ... end`, `local type " .. head ..
      " = ...` or import it with `local type " .. head .. " = require(\"...\")`"
    if alias ~= nil then
      fix = "declare the type instead of the variable: `local type " .. head .. " = " .. alias .. "`"
    end
    report("not_a_type", t.first, quoted(head) .. " is " .. with_article(KIND_WORDS[v.kind]) .. ", a value, and names no type", -- checked: index_may_be_nil
      fix, place_of(v.declared))
  end
end

-- Settles which nested types named `name` a use reaches by their qualified names, as far as the scopes now open
-- say: a nested type is reached where the innermost binding of its outermost declaration's name is that declaration.
-- One whose name nothing binds yet waits for a scope around, which a deferred use (a signature, a record's field)
-- also sees declared after it; one bound to anything else (a local that shadows it) is not reached.
local function settle_nested(name: string, settled: mut {Nested: boolean}, reached: mut {Nested})
  for _, n in ipairs(S.nested_types[name] or {}) do
    local bound = if settled[n] == true then nil else lookup(n.outer.name) end
    if bound ~= nil then
      settled[n] = true
      if bound == n.outer then
        reached[#reached + 1] = n
      end
    end
  end
end

-- The type name `t` that nothing declares; `reached` holds the nested types of its name the use reaches, for a use
-- that waited for its scopes to end, and the scopes open now settle them for one that did not.
local function unknown_type(t: Ast.TypeName, head: string, reached?: mut {Nested})
  local guess, at = nearest(head, true)
  local nested: mut {Nested} = reached or {}
  if reached == nil then
    settle_nested(head, {}, nested)
  end
  S.unknown[#S.unknown + 1] = { token = t.first, name = head, what = "type", guess = guess, guess_at = at, nested = nested }
end

-- Looks for the pending type names that the scope at `depth`, which ends, declares; what it does not
-- declare waits for the scope around it, and at the chunk's end is unknown.
resolve_pending = function(depth: integer)
  local pending = S.pending
  local n = #pending
  local first = n + 1
  while first > 1 and pending[first - 1].depth >= depth do -- checked: nil_not_allowed
    first = first - 1
  end
  -- The names of the ending scope are taken off the end, and those it passes on to the scope around it go back, in order.
  local taken: mut {Pending} = {}
  for i = first, n do
    taken[#taken + 1] = pending[i] -- checked: index_may_be_nil
  end
  for _ = first, n do
    pending[#pending] = nil
  end
  for _, p in ipairs(taken) do
    local v = lookup(p.name)
    if v ~= nil then
      type_use(p.node, v)
    else
      settle_nested(p.name, p.settled, p.reached)
      if depth > 1 then
        p.depth = depth - 1 -- checked: field_fixed
        pending[#pending + 1] = p
      else
        unknown_type(p.node, p.name, p.reached)
      end
    end
  end
end

-- The head of the type name `t`.
local function use_type(t: Ast.TypeName)
  local path = t.path
  local head = path[1]
  if head == nil then
    return
  end
  local bound = #path == 1 and Scopes.bounds[head] == true
  if #path == 1 and Scopes.primitives[head] == true and not bound then
    return
  end
  local v = lookup(head)
  if v ~= nil then
    type_use(t, v)
    return
  end
  if bound then
    return
  end
  local declared = S.declared[head]
  if declared ~= nil and (declared.space ~= "value" or #path > 1) then
    add_global(S.globals, head, t.id) -- checked: view_as_mut
  elseif S.defer then
    table.insert(S.pending, { node = t, name = head, depth = math.min(#S.marks, S.floor), settled = {}, reached = {} })
  else
    unknown_type(t, head)
  end
end

-- Walking ---------------------------------------------------------------------

local ty: function(t: Ast.Type)
local exp: function(e: Ast.Exp)
local stats: function(list: {Ast.Stat})
local stat: function(s: Ast.Stat)
local typedecl: function(d: Ast.Node, nested: boolean)

local function walk_types(list: {Ast.Type}) -- checked: not_assigned
  for i = 1, #list do
    ty(list[i]) -- checked: index_may_be_nil
  end
end

local function narrows(n: Ast.Narrows)
  local params = S.params
  local bound = params ~= nil and params[n.param] or nil -- checked: and_ternary
  if bound == nil then
    report("unknown_parameter", n.first, "the narrowing return names " .. quoted(n.param) ..
        ", which is no parameter of this function",
      "write the name of a parameter before `is`: `" .. (if n.asserts then "asserts " else "" end) .. "v is T` for a parameter `v`")
    return
  end
  if bound > 0 then
    S.resolved[n.id] = bound
  end
  ty(n.type)
end

local function walk_rets(r: Ast.Rets?, params: {string: integer})
  if r == nil then
    return
  end
  local saved = S.params
  S.params = params
  local lists = r.lists
  for i = 1, #lists do
    local list = lists[i]
    for j = 1, #list do -- checked: nil_not_allowed
      local item = list[j] -- checked: nil_not_allowed
      if (item.kind == "Narrows") then -- checked: nil_not_allowed
        narrows(item)
      else
        ty(item)
      end
    end
  end
  S.params = saved
end

local function walk_typeparams(list: {Ast.TypeParam})
  for i = 1, #list do
    local p = list[i]
    declare(p.name, "typeparam", p.name.first, true, nil, false) -- checked: nil_not_allowed*2
  end
  for _, p in ipairs(list) do
    for _, constraint in ipairs(p.constraints) do
      ty(constraint)
    end
  end
end

ty = function(t: Ast.Type)
  if (t.kind == "TypeName") then
    use_type(t)
    walk_types(t.args)
  elseif (t.kind == "TypeArray") then
    ty(t.element)
  elseif (t.kind == "TypeMap") then
    ty(t.key)
    ty(t.value)
  elseif (t.kind == "TypeRecord") then
    for _, field in ipairs(t.fields) do
      ty(field.type)
    end
  elseif (t.kind == "TypeUnion") then
    walk_types(t.members)
  elseif (t.kind == "TypeOptional") then
    ty(t.inner)
  elseif (t.kind == "TypeMut") then
    ty(t.inner)
  elseif (t.kind == "TypeFunction") then
    local deferring = S.defer
    S.defer = true
    open(t.last)
    walk_typeparams(t.typeparams)
    local named: mut {string: integer} = {}
    for _, p in ipairs(t.params) do
      ty(p.type)
      local name = p.name
      if name ~= nil then
        named[name] = 0
      end
    end
    walk_rets(t.rets, named)
    close()
    S.defer = deferring
  end
end

-- Walks a function: its parameters, return list and body. `typeparams` are declared by the
-- construct that holds it, in a scope around `id`'s. `implicit` is the function statement
-- whose refused colon form gives it a `self`.
local function walk_function(id: integer, last: integer, params: {Ast.Param}, rets: Ast.Rets?, -- checked: not_assigned
                             body: Ast.Block, implicit: Ast.Function?)
  push_frame(id, last)
  open(last)
  local deferring = S.defer
  S.defer = true
  -- The names of the signature are looked for outside the function, not among its parameters and locals.
  local floor = S.floor
  S.floor = #S.marks - 1
  local named: mut {string: integer} = {}
  for _, p in ipairs(params) do
    local t = p.type
    if t ~= nil then
      ty(t)
    end
    local binding = p.name
    if binding ~= nil then
      named[binding.name] = binding.id
    end
  end
  walk_rets(rets, named)
  S.floor = floor
  if implicit ~= nil then
    local path = implicit.path
    local at = path[#path].first - 1 -- checked: nil_not_allowed
    local self_binding: Ast.Binding = { kind = "Binding", id = implicit.id, first = at, last = at, name = "self" }
    declare(self_binding, "param", at, false, nil, false)
  end
  for _, p in ipairs(params) do
    local binding = p.name
    if binding ~= nil then
      declare(binding, "param", binding.first, true, nil, false)
    end
  end
  S.own = nil
  S.defer = false
  local returning = S.returning
  S.returning = false
  stats(body.stats)
  if S.returning and rets == nil then S.unlisted[id] = true end
  S.returning = returning
  S.defer = deferring
  close()
  pop_frame()
end

local function walk_block(b: Ast.Block)
  open(b.close)
  stats(b.stats)
  close()
end

local function walk_fn(fn: Ast.Fn, typeparams: {Ast.TypeParam}, implicit: Ast.Function?)
  -- Type parameters are visible in the signature and the body.
  open(fn.last)
  -- A constraint may name a type declared later, as the types of the signature may.
  local deferring = S.defer
  S.defer = true
  walk_typeparams(typeparams)
  S.defer = deferring
  walk_function(fn.id, fn.last, fn.params, fn.rets, fn.body, implicit)
  close()
end

local function walk_items(items: {Ast.Item}) -- checked: not_assigned
  for i = 1, #items do
    local item = items[i]
    if (item.kind == "Positional") or (item.kind == "Spread") then -- checked: nil_not_allowed
      exp(item.value)
    elseif (item.kind == "Named") then
      exp(item.value)
    elseif (item.kind == "Keyed") then
      exp(item.key)
      exp(item.value)
    end
  end
end

local function walk_exps(list: {Ast.Exp})
  for i = 1, #list do
    exp(list[i]) -- checked: index_may_be_nil
  end
end

-- The expression `e` when it is not one of the kinds that has a left side the walk goes down.
local function leaf(e: Ast.Exp)
  if (e.kind == "Name") then
    use_name(e, false)
  elseif (e.kind == "Paren") then
    exp(e.inner)
  elseif (e.kind == "FunctionLit") then
    walk_fn(e.fn, {}, nil)
  elseif (e.kind == "Table") then
    walk_items(e.items)
  elseif (e.kind == "Unary") then
    exp(e.operand)
  elseif (e.kind == "IfExp") then
    for _, arm in ipairs(e.arms) do
      exp(arm.cond)
      exp(arm.value)
    end
    exp(e.else_value)
  end
end

-- The rest of an expression whose left side has been walked.
local function finish(e: Ast.Exp)
  if (e.kind == "Binary") then
    exp(e.right)
  elseif (e.kind == "Call") then
    walk_exps(e.args)
  elseif (e.kind == "MethodCall") then
    walk_exps(e.args)
  elseif (e.kind == "Index") then
    exp(e.key)
  elseif (e.kind == "IsTest") or (e.kind == "Cast") then
    ty(e.type)
  end
end

exp = function(e: Ast.Exp)
  local spine = S.spine
  local floor = S.top
  local top = floor
  local cur = e
  while true do
    local nxt: Ast.Exp = nil -- checked: nil_not_allowed
    if (cur.kind == "Binary") then
      nxt = cur.left
    elseif (cur.kind == "Call") then
      nxt = cur.callee
    elseif (cur.kind == "Field") then
      nxt = cur.object
    elseif (cur.kind == "Index") then
      nxt = cur.object
    elseif (cur.kind == "MethodCall") then
      nxt = cur.object
    elseif (cur.kind == "IsTest") then
      nxt = cur.value
    elseif (cur.kind == "Cast") then
      nxt = cur.value
    end
    if nxt == nil then -- checked: compare_disjoint
      break
    end
    top = top + 1
    spine[#spine + 1] = cur
    cur = nxt
  end
  S.top = top
  leaf(cur)
  for i = top, floor + 1, -1 do
    local node = spine[i]
    spine[#spine] = nil
    S.top = i - 1
    finish(node) -- checked: nil_not_allowed
  end
  S.top = floor
end

-- The `require("module")` a call is, with `require` not shadowed: the module, else "".
local function required(e: Ast.Exp?): string
  if e ~= nil and (e.kind == "Call") then
    local callee = e.callee
    local args = e.args
    if (callee.kind == "Name") and callee.text == "require" and callee.binding == nil and #args == 1 then
      local first = args[1]
      if (first.kind == "String") then
        return first.value
      end
    end
  end
  return ""
end

-- The text `a.b.c` of a name or a chain of fields on one, nil for any other expression.
local function dotted(e: Ast.Exp?): string?, Ast.Name?
  local parts: mut {string} = {}
  local head: Ast.Name = nil -- checked: nil_not_allowed
  local cur = e
  while cur ~= nil and (cur.kind == "Field") do
    parts[#parts + 1] = cur.name
    cur = cur.object
    if #parts > 8 then
      return nil, nil
    end
  end
  if cur ~= nil and (cur.kind == "Name") and #parts > 0 then
    head = cur
    parts[#parts + 1] = cur.text
    local ordered: mut {string} = {}
    for i = #parts, 1, -1 do
      ordered[#ordered + 1] = assert(parts[i])
    end
    return table.concat(ordered, "."), head
  end
  return nil, nil
end

local function stat_local(s: Ast.Local)
  walk_types(s.types)
  local values = s.values
  walk_exps(values)
  local bindings = s.bindings
  local is_global = s.scope == "global"
  for i = 1, #bindings do
    local b = bindings[i]
    local value = values[i]
    local copy: Ast.Name? = nil
    if value ~= nil and (value.kind == "Name") and value.text == b.name then -- checked: nil_not_allowed
      copy = value
    end
    local v = declare(b, "local", s.last + 1, true, copy, is_global) -- checked: nil_not_allowed
    if b ~= nil and value ~= nil and ((value.kind == "FunctionLit" and S.unlisted[value.fn.id] == true) or
        (value.kind == "Name" and value.binding ~= nil and S.unlisted[value.binding!] == true)) then
      S.unlisted[b.id] = true
    end
    if #bindings == 1 and #values == 1 then
      v.module = required(value) -- checked: field_fixed
      -- Offered as the fix only where the chain starts at a module or a type.
      local text, head = dotted(value)
      local bound: Scopes.Var? = nil
      if head ~= nil then
        local id = head.binding
        if id ~= nil then
          bound = S.vars[id]
        end
      end
      if bound ~= nil and (bound.module ~= "" or bound.space ~= "value") then
        v.alias = text -- checked: field_fixed
      end
    end
  end
end

local function stat_assign(s: Ast.Assign)
  walk_exps(s.values)
  local targets = s.targets
  for i = 1, #targets do
    local target = targets[i]
    if (target.kind == "Name") then -- checked: nil_not_allowed
      -- Set here: a target before this one may hold a function with assignments of its own.
      S.assign_end = s.last
      use_name(target, true)
    else
      exp(target)
    end
  end
end

local KINDS <const>: {string: Scopes.Kind} = {
  Record = "record", Interface = "interface", Class = "class", Enum = "enum", IntegerEnum = "integer_enum", Alias = "alias",
  Import = "import",
}

typedecl = function(d: Ast.Node, nested: boolean) -- checked: not_assigned
  local name: Ast.Binding = nil -- checked: nil_not_allowed
  local scope: Ast.Scope? = nil
  local typeparams: {Ast.TypeParam} = {}
  local supers: {Ast.TypeName} = {}
  local array: Ast.Type? = nil
  local members: {Ast.Member} = {}
  local aliased: Ast.Type? = nil
  if (d.kind == "Record") then
    name, scope, typeparams, supers, array, members = d.name, d.scope, d.typeparams, d.supers, d.array, d.members
  elseif (d.kind == "Interface") then
    name, scope, typeparams, supers, members = d.name, d.scope, d.typeparams, d.supers, d.members
  elseif (d.kind == "Class") then
    name, scope, typeparams, supers, members = d.name, d.scope, d.typeparams, d.supers, d.members
  elseif (d.kind == "Enum") then
    name, scope = d.name, d.scope
  elseif (d.kind == "Alias") then
    name, scope, typeparams, aliased = d.name, d.scope, d.typeparams, d.type
  elseif (d.kind == "Import") then
    name, scope = d.name, d.scope
  else
    return
  end
  local schema_value = if (d.kind == "Class") then d.schema_value else nil end
  if schema_value ~= nil then
    -- The DDL of `local schema Name = <exp>` reads the locals it joins, before its own name is declared.
    exp(schema_value)
  end
  -- An alias does not see its own name, so that `type Node = Node` inside a record names the `Node`
  -- around it; the name is declared once its type is walked.
  local v: Scopes.Var? = nil
  if d.kind ~= "Alias" then
    local key = if (d.kind == "Enum") and d.numeric == true then "IntegerEnum" else d.kind end
    v = declare(name, KINDS[key], name.first, not nested, nil, scope == "global") -- checked: index_may_be_nil
    v.nested = nested -- checked: field_fixed
  end
  local outermost = S.enclosing_var
  if nested and outermost ~= nil then
    local entry: Nested = { qualified = table.concat(S.enclosing, ".") .. "." .. name.name, token = name.first, outer = outermost }
    local list: mut {Nested} = S.nested_types[name.name] or {}
    list[#list + 1] = entry
    S.nested_types[name.name] = list
  end
  if (d.kind == "Import") and v ~= nil then
    v.module = d.module -- checked: field_fixed
  end
  if d.kind == "Enum" or d.kind == "Import" then
    return
  end
  local deferring = S.defer
  S.defer = true
  open(base_of(d).last)
  -- A declaration that is not a member (one in a method's body) starts a qualified name of its own.
  local outer, outer_var = S.enclosing, S.enclosing_var
  if not nested then
    S.enclosing, S.enclosing_var = {}, v
  end
  S.enclosing[#S.enclosing + 1] = name.name
  walk_typeparams(typeparams)
  walk_types(supers)
  if array ~= nil then
    ty(array)
  end
  if aliased ~= nil then
    ty(aliased)
  end
  for i = 1, #members do
    local m = members[i]
    if (m.kind == "FieldDecl") then -- checked: nil_not_allowed
      ty(m.type)
    elseif (m.kind == "Method") then
      -- A method's type parameters are visible in its signature and body, as a function's are.
      open(m.last)
      local deferring_method = S.defer
      S.defer = true
      walk_typeparams(m.typeparams)
      S.defer = deferring_method
      walk_function(m.id, m.last, m.params, m.rets, m.body, nil)
      if S.unlisted[m.id] == true then S.unlisted_members[m.name.name] = true end
      close()
    elseif KINDS[m.kind] ~= nil then
      typedecl(m, true)
    end
  end
  S.enclosing[#S.enclosing] = nil
  S.enclosing, S.enclosing_var = outer, outer_var
  close()
  S.defer = deferring
  if d.kind == "Alias" then
    local alias = declare(name, KINDS[d.kind], name.first, not nested, nil, scope == "global") -- checked: index_may_be_nil
    alias.nested = nested -- checked: field_fixed
  end
end

local function stat_function(s: Ast.Function)
  local path = s.path
  local first = path[1]
  local colon = false
  if #path == 2 then
    use_name(first, false) -- checked: nil_not_allowed
    colon = S.tokens.text[path[2].first - 1] == ":" -- checked: nil_not_allowed
  end
  walk_fn(s.fn, s.typeparams, colon and s or nil) -- checked: and_ternary
  local named = path[#path]
  if named ~= nil and S.unlisted[s.fn.id] == true then S.unlisted_members[named.text] = true end
end

local function stat_if(s: Ast.If)
  for _, arm in ipairs(s.arms) do
    exp(arm.cond)
    walk_block(arm.body)
  end
  local other = s.else_body
  if other ~= nil then
    walk_block(other)
  end
end

local function stat_for_num(s: Ast.ForNum)
  exp(s.from)
  exp(s.to)
  local step = s.step
  if step ~= nil then
    exp(step)
  end
  enter_loop(s.id)
  open(s.body.close)
  local v = declare(s.var, "loop", s.body.first, true, nil, false)
  v.readonly = true -- checked: field_fixed
  stats(s.body.stats)
  close()
  leave_loop(s.id)
end

local function stat_for_in(s: Ast.ForIn)
  walk_exps(s.iterators)
  enter_loop(s.id)
  open(s.body.close)
  for i, binding in ipairs(s.vars) do
    local v = declare(binding, "loop", s.body.first, true, nil, false)
    v.readonly = i == 1 -- checked: field_fixed
  end
  stats(s.body.stats)
  close()
  leave_loop(s.id)
end

stat = function(s: Ast.Stat)
  if (s.kind == "Local") then
    stat_local(s)
  elseif (s.kind == "Assign") then
    stat_assign(s)
  elseif (s.kind == "CallStat") then
    exp(s.call)
  elseif (s.kind == "LocalFunction") then
    local own = declare(s.name, "function", s.name.first, true, nil, false)
    own.fn = s.fn.id -- checked: field_fixed
    S.own = own
    walk_fn(s.fn, s.typeparams, nil)
    S.own = nil
    if S.unlisted[s.fn.id] == true then S.unlisted[s.name.id] = true end
  elseif (s.kind == "Function") then
    stat_function(s)
  elseif (s.kind == "Return") then
    walk_exps(s.values)
    -- One call alone may answer nothing: `return done()` ends a function that returns no value too.
    local only = s.values[1]
    if only ~= nil and (#s.values > 1 or (only.kind ~= "Call" and only.kind ~= "MethodCall")) then
      S.returning = true
    end
  elseif (s.kind == "Do") then
    walk_block(s.body)
  elseif (s.kind == "If") then
    stat_if(s)
  elseif (s.kind == "While") then
    enter_loop(s.id)
    exp(s.cond)
    walk_block(s.body)
    leave_loop(s.id)
  elseif (s.kind == "Repeat") then
    enter_loop(s.id)
    open(s.last)
    stats(s.body.stats)
    exp(s.cond)
    close()
    leave_loop(s.id)
  elseif (s.kind == "ForNum") then
    stat_for_num(s)
  elseif (s.kind == "ForIn") then
    stat_for_in(s)
  elseif KINDS[s.kind] ~= nil then
    typedecl(s, false)
  end
end

stats = function(list: {Ast.Stat})
  for i = 1, #list do
    stat(list[i]) -- checked: index_may_be_nil
  end
end

-- The end of a run -------------------------------------------------------------

-- Settles whether an assignment to `v` may run after each function that captures it is made.
local function settle(v: Scopes.Var)
  local ends, loops = S.write_end[v], S.write_loop[v]
  if ends == nil or loops == nil then
    return
  end
  local newest = 0
  for i = 1, #ends do
    newest = math.max(newest, assert(ends[i]))
  end
  -- The loops inside the scope of `v` that hold an assignment, and so any function made in one of them.
  local level, parent = S.loop_level, S.loop_parent
  local floor = level[v.loop] or 0
  local holding: mut {integer: boolean} = {}
  for i = 1, #loops do
    local loop = loops[i]
    while loop ~= 0 and level[loop] > floor and holding[loop] ~= true do -- checked: nil_not_allowed
      holding[loop] = true
      loop = assert(parent[loop])
    end
  end
  for _, c in ipairs(v.captures) do
    if newest >= S.made[c.fn] then -- checked: nil_not_allowed
      c.after = true -- checked: field_fixed
    else
      local loop = S.entry_of[c.fn]
      while loop ~= 0 and level[loop] > floor and not c.after do -- checked: nil_not_allowed*2
        c.after = holding[loop] == true -- checked: field_fixed, nil_not_allowed
        loop = assert(parent[loop]) -- checked: nil_not_allowed
      end
    end
  end
end

-- `items` in prose: "a", "a and b", "a, b and c", with `last` (" and ") before the last.
local function listed(items: {string}, last?: string): string
  local final = items[#items] or ""
  if #items <= 1 then
    return final
  end
  return table.concat(items, ", ", 1, #items - 1) .. (last or " and ") .. final
end

-- The errors of the names no binding or declared global holds.
local function unknown_errors()
  if #S.unknown == 0 then
    return
  end
  -- The bindings by token, of the names that are unknown somewhere, to find the one declared after a use.
  local by_name: mut {string: {Scopes.Var}} = {}
  for _, u in ipairs(S.unknown) do
    if u.what ~= "type" then
      by_name[u.name] = {}
    end
  end
  for _, v in ipairs(S.list) do
    local held = by_name[v.name]
    if held ~= nil then
      held[#held + 1] = v -- checked: view_written
    end
  end
  for _, held in pairs(by_name) do
    table.sort(held, function(a: Scopes.Var, b: Scopes.Var): boolean -- checked: overload_none -- untyped: call
      return a.declared < b.declared
    end)
  end
  for _, u in ipairs(S.unknown) do
    local name = u.name
    local later: Scopes.Var? = nil
    if u.what ~= "type" then
      -- The first declaration after the use, then the next few: one whose scope holds the use.
      local held = by_name[name] or {}
      local low, high = 1, #held + 1
      while low < high do
        local middle = (low + high) // 2
        if held[middle].declared > u.token then -- checked: nil_not_allowed
          high = middle
        else
          low = middle + 1
        end
      end
      for i = low, math.min(#held, low + 49) do
        local v = held[i]
        if v.to >= u.token and v.space ~= "type" then -- checked: nil_not_allowed*2
          later = v
          break
        end
      end
    end
    local hint = ""
    if u.guess ~= "" then
      local at = u.guess_at
      hint = "if you meant " .. quoted(u.guess) .. (if at ~= nil then " (declared at " .. tostring(at.y) .. ":" .. tostring(at.x) .. ")" else
        ", which is declared for every program" end) .. ", write that; otherwise "
    end
    local msg: string
    local fix: string
    local other: Scopes.Place? = nil
    local code: Scopes.Code = "unknown_variable"
    local nested = u.nested or {}
    local first = nested[1]
    if u.what == "type" and first ~= nil then
      code = "unknown_type"
      local homes: mut {string} = {}
      local spelled: mut {string} = {}
      for _, n in ipairs(nested) do
        homes[#homes + 1] = quoted(n.qualified:sub(1, #n.qualified - #name - 1)) .. " (" .. shown(n.token) .. ")"
        spelled[#spelled + 1] = quoted(n.qualified)
      end
      msg = "the type " .. quoted(name) .. " is not in scope here: it is nested in " .. listed(homes)
      fix = hint .. "write " .. listed(spelled, " or ") .. ", or alias " .. (if #nested > 1 then "the one meant" else "it" end) ..
        " above with `local type " .. name .. " = " .. first.qualified .. "`"
      other = place_of(first.token)
    elseif u.what == "type" then
      code = "unknown_type"
      msg = "the type " .. quoted(name) .. " is not declared"
      fix = hint .. "declare it above with `local record " .. name .. " ... end`, `local enum " .. name ..
        " ... end` or `local type " .. name .. " = ...`, or import it with `local type " .. name ..
        " = require(\"...\")`; a program may use `any`, `boolean`, `integer`, `never`, `number` " ..
        "and `string` with no declaration"
    elseif later ~= nil then
      msg = quoted(name) .. " is used before the " .. KIND_WORDS[later.kind] .. " " .. quoted(name) .. -- checked: nil_not_allowed
        " that is declared at " .. shown(later.declared)
      fix = "Lua sees only what is declared above a use: move the declaration of " .. quoted(name) ..
        " (line " .. S.tokens.y[later.declared] .. ") above this line, or declare `local " .. name .. -- checked: nil_not_allowed
        ": <its type>` here and assign it where it is declared now"
      other = place_of(later.declared)
    elseif u.what == "assigned" then
      msg = quoted(name) .. " is assigned but declared nowhere"
      fix = hint .. "declare it with `local " .. name .. " = ...` above this assignment; a program declares no " ..
        "globals of its own"
    else
      msg = quoted(name) .. " is not declared"
      fix = hint .. "declare it with `local " .. name .. " = ...` above this use, or require its module with " ..
        "`local " .. name .. " = require(\"...\")`; a program declares no globals of its own"
    end
    local old = LUA_51[name]
    if old ~= nil and u.what == "variable" and later == nil then
      fix = hint .. old
    end
    report(code, u.token, msg, fix, other)
  end
end

function Scopes.build(chunk: Ast.Chunk, name: string, declared: {string: Scopes.Global}): Scopes.Scoped
  local tokens = chunk.tokens
  reset(tokens, name, declared)
  if next(declared) == nil then
    S.guessed = GUESSES
  end
  push_frame(chunk.id, chunk.last)
  open(chunk.last)
  stats(chunk.body.stats)
  close()
  pop_frame()
  for _, v in ipairs(S.captured) do
    settle(v)
  end
  unknown_errors()
  local order: mut {Scopes.Error: integer} = {}
  local errors = S.errors
  for i, e in ipairs(errors) do
    order[e] = i
  end
  table.sort(errors, function(a: Scopes.Error, b: Scopes.Error): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return order[a] < order[b] -- checked: nil_not_allowed
  end)
  local answer: Scopes.Scoped = {
    vars = S.vars, list = S.list, resolved = S.resolved, globals = S.globals, global_writes = S.global_writes,
    unlisted = S.unlisted, unlisted_members = S.unlisted_members,
    errors = errors,
  }
  reset(NO_TOKENS, "", {})
  return answer
end

-- What a chunk declares, by the chunk: a parse that many builds share (the library's, one per process) is scoped once,
-- not once a build. A chunk's syntax is read and not written, so what it declares stays what it was.
local declared_of: mut {Ast.Chunk: {string: Scopes.Global}} = setmetatable({}, { __mode = "k" })

function Scopes.declared(chunk: Ast.Chunk): {string: Scopes.Global}
  local known = declared_of[chunk]
  if known ~= nil then
    return known
  end
  local scoped = Scopes.build(chunk, "", {})
  local out: mut {string: Scopes.Global} = {}
  for _, v in ipairs(scoped.list) do
    if v.exported then
      out[v.name] = { space = v.space, const = v.attr == "const" }
    end
  end
  declared_of[chunk] = out
  return out
end

function Scopes.in_scope(scoped: Scopes.Scoped, at: integer): {string: Scopes.Var}
  local out: mut {string: Scopes.Var} = {}
  for _, v in ipairs(scoped.list) do
    if v.from <= at and at <= v.to then
      local held = out[v.name]
      if held == nil or v.from >= held.from then
        out[v.name] = v
      end
    end
  end
  return out
end

function Scopes.unused_name(scoped: Scopes.Scoped, name: string): string
  local longest = -1
  for _, var in ipairs(scoped.list) do
    if var.name:sub(1, #name) == name then
      longest = math.max(longest, #var.name - #name)
    end
  end
  for used in pairs(scoped.globals) do
    if used:sub(1, #name) == name then
      longest = math.max(longest, #used - #name)
    end
  end
  return name .. ("_"):rep(longest + 1)
end

local codes: mut {Scopes.Code} = {}
for i, r in ipairs(SyntaxCodes.scopes) do
  codes[i] = r.code
end
Scopes.codes = codes

return Scopes
