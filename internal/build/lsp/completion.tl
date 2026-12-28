--- Completion for `cosmic lsp` ([`internal.build.lsp.session`]): what can be typed at the cursor.
---
--- What completion offers depends on the cursor's position in the lexer's tokens and what the parser recovers:
---
--- - In a single-line or multi-line comment or string (`--[[ ]]`, `[[ ]]`, `[==[ ]==]`): nothing. Right after a
---   comment or string, completion behaves as in any other code.
--- - Inside `require("`: the modules listed by the working database ([`source.View`]'s `modules`) and the public
---   modules known to the docs whose names start with the typed prefix.
--- - After `x.` or `x:`: the members of the receiver's type. The receiver is any chain of names, calls and indexes
---   (`a.b`, `f().x`, `a[1].x`, `m.f():x`), which the parser reads back from the tokens before the separator. The
---   chain may start with a local, a parameter, a function or type of the document, a required module, or a standard
---   library global. The receiver's type comes from the checker, including narrowing (`x` after `if x is T then`). If
---   the checker has no type for it, completion derives the type from the declared types of the names, the members,
---   the element of an array or map, and the return type of a function. `.` offers a record's or class's fields and
---   methods, an interface's fields and methods (its own and those of the interfaces it lists), the functions of a
---   module or of a declaration used as a value, an enum's values, and for a string (`("x"):`, `s:`), the functions
---   of `string` as methods. `:` offers the methods. A member from a type stored in rows uses its written type as
---   `detail` and its symbol's `docs` text as `documentation` ([`source.members`]), or none if the text has no doc
---   comment. Those rows come from the staged or open unsaved module, from the checked text for the document's own
---   module, and from the tool's built-in data for standard library `cosmic.*` modules. An interface resolves the
---   other interfaces it lists using the checker, whether in the same module or another. A field whose type the
---   checker resolves to a function is offered as a function. The checker's declarations are used for any type that
---   rows cannot name unambiguously: a name declared twice in a module or block, a module generated from another file
---   ([`cosmic.sys`]), an interface that lists another interface without rows, and text with no rows (such as text
---   that does not parse). In those cases, `detail` is the signature from the docs database if present, or otherwise
---   the checker's type, and `documentation` is the docs text.
--- - In a type position, wherever the grammar expects one (after `:`, `is`, `<` and `,` of type arguments, `{`, `|`,
---   a return type, `local type T =`, a record field, ...): the types in scope and the primitive types. After
---   `point.` in a type position, only the types nested in `point`'s declaration ([`Declarations.Program`]'s
---   `entries`), with no fields or functions.
--- - Anywhere else, the names in scope: the locals, parameters, functions and types visible at the cursor
---   ([`Scopes.in_scope`]), followed by the standard library globals.
---
--- Items are ordered (`sortText`) by how near a name's scope is, then by how often the text uses that name. Members
--- of a type and modules in a `require` are ordered by how often the text uses them. If an editor requests an item's
--- documentation when chosen (`resolveSupport`), the list omits the docs database text for members and includes the
--- place to ask again ([`completion.resolve`]). If an editor supports snippets, a function is offered as a call with
--- a placeholder for each parameter, unless `(` follows the cursor.
---
--- Text being typed (`p.`) does not parse. If the document's own check reads nothing, completion checks the text with
--- a placeholder name at the cursor as far as the parser recovers its tree ([`check.probe`]). This gives the
--- checker's types for the current text, including narrowing at the cursor, results of generic calls, and names
--- declared since, regardless of which statements are broken. What is being typed at the cursor is read from the
--- current text with the placeholder in place: the lexer tells whether the cursor is in a comment or string, and the
--- parser tells which node holds the placeholder. Nothing is offered in a document that the checker read nothing of.

local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local Driver = require("lang.driver")
local Lexer = require("lang.lexer")
local Report = require("lang.syntax_report")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local check = require("internal.build.lsp.check")
local source = require("internal.build.lsp.source")
local Doc = require("cosmic.doc")
local hover = require("internal.build.lsp.hover")
local link_text = require("internal.cosmic.link_text")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")

local record completion
  --- Completion options for the editor and the document being completed.
  record Options
    uri: string
    --- Whether a function is inserted with a placeholder for each of its parameters.
    snippets: boolean
    --- Whether to omit item documentation from the list until the item is chosen ([`completion.resolve`]).
    lazy: boolean
    --- The name of the single member whose items are requested when completing an item again.
    only: string?
  end

  --- What is typed at the cursor.
  record Context
    --- "modules", "members", "types" or "names".
    mut what: string
    --- The part of the name typed already, and the byte of the line it starts at.
    mut prefix: string
    mut start: integer
    --- For "members": whether the separator is `:`.
    mut method: boolean
    --- For "members": whether the cursor is in a type position (`local p: point.`), where only the types nested in the
    --- receiver's declaration are offered.
    mut types: boolean
  end

  --- A member of a declaration.
  record Member
    name: string
    --- Nil for an enum's value.
    type: Types.Type?
    method: boolean
    --- Whether only a method call reaches the member: a function of a record that no field of the value holds
    --- ([`receiving`]).
    called?: boolean
    --- If the member is a row: its type as written, its documentation and its kind.
    row: source.MemberRow?
    --- The parameter names from the member's declaration ([`Declarations.Program`]'s `params`), if it is a function
    --- field that the rows do not hold.
    params?: {string}
  end
end

local type Context = completion.Context
local type Member = completion.Member

-- The protocol's CompletionItemKind.
local METHOD <const> = 2
local FUNCTION <const> = 3
local FIELD <const> = 5
local VARIABLE <const> = 6
local CLASS <const> = 7
local INTERFACE <const> = 8
local MODULE <const> = 9
local ENUM <const> = 13
local ENUM_MEMBER <const> = 20
local STRUCT <const> = 22
local TYPE_PARAMETER <const> = 25

--- The name that replaces the cursor's word in the text the parser reads. No program uses it.
local PLACEHOLDER <const> = "COSMIC_COMPLETION_HERE"

--- Prefix placed before a receiver so the receiver is the value of a statement the parser takes whole.
local HEAD <const> = "local _ = "

--- Returns the lexical context before byte `at` of the text for `tokens`: "comment", "quoted" (in a string opened by
--- a quote on its line, which `require("` completes), "string" (in a long string), or "code". The lexer reads the
--- whole text, so multiline comments and strings are detected. The end of a line comment or of a string left open at
--- the end of its line counts as inside. The byte after a closed comment or string does not.
local function lexical(tokens: Lexer.Tokens, at: integer): string
  local low, high = 1, Lexer.count(tokens)
  -- The first token that starts at or after the cursor: the comments before it are the nearest before the cursor.
  while low < high do
    local middle = (low + high) // 2
    if Lexer.offset(tokens, middle) >= at then
      high = middle
    else
      low = middle + 1
    end
  end
  local comments = tokens.comments[low]
  if comments ~= nil then
    for _, comment in ipairs(comments) do
      local stop = comment.offset + comment.length
      if at >= comment.offset + 2 then
        if comment.text:match("^%-%-%[=*%[") ~= nil then
          if at < stop then return "comment" end
        elseif at <= stop then
          return "comment"
        end
      end
    end
  end
  if low > 1 then
    local token = low - 1
    local kind = Lexer.kind(tokens, token)
    local text = Lexer.text(tokens, token)
    local quote = text:sub(1, 1) == '"' or text:sub(1, 1) == "'"
    local stop = Lexer.stop(tokens, token)
    if kind == "string" and at < stop then
      if quote then return "quoted" end
      return "string"
    elseif kind == "$ERR$" and at <= stop then
      -- A form left open: a string to the end of its line, a long string or a long comment to the end of the text.
      if quote then return "quoted" end
      if text:match("^%-%-") ~= nil then return "comment" end
      if text:match("^%[=*%[") ~= nil then return "string" end
    end
  end
  return "code"
end

--- Returns the index of the token that opens the bracket closed by `close`, or nil if no earlier token opens it.
local function opener(tokens: Lexer.Tokens, close: integer): integer?
  local depth = 0
  for at = close, 1, -1 do
    local kind = Lexer.kind(tokens, at)
    if kind == ")" or kind == "]" or kind == "}" then
      depth = depth + 1
    elseif kind == "(" or kind == "[" or kind == "{" then
      depth = depth - 1
      if depth == 0 then return at end
    end
  end
  return nil
end

--- Returns the index of the first token of the receiver ending at token `last`: a name or parenthesised expression
--- followed by any number of fields (`.x`), methods (`:x`), calls (with parentheses, a string, or a table), and
--- indexes, or a string literal. Returns nil if the tokens do not form a receiver.
local function receiver_start(tokens: Lexer.Tokens, last: integer, types: boolean): integer?
  local at = last
  while at >= 1 do
    local kind = Lexer.kind(tokens, at)
    if kind == "identifier" then
      local sep = at - 1
      -- In a type position, `:` annotates (`local v: shapes.`) and is not a method call.
      if sep > 1 and (Lexer.kind(tokens, sep) == "." or (Lexer.kind(tokens, sep) == ":" and not types)) then
        at = sep - 1
      else
        return at
      end
    elseif kind == "keyword" and at > 2 and (Lexer.kind(tokens, at - 1) == "." or (Lexer.kind(tokens, at - 1) == ":" and not types)) then
      -- A keyword after `.` or `:` names a field (`r.end.`), never a receiver of its own.
      at = at - 2
    elseif kind == "string" then
      -- A string is the argument of a call if a callee ends before it. Otherwise, it is the receiver itself.
      local callee = at - 1
      local before: Lexer.Kind = "$EOF$"
      if callee >= 1 then before = Lexer.kind(tokens, callee) end
      if before == "identifier" or before == ")" or before == "]" then
        at = callee
      else
        return at
      end
    elseif kind == ")" or kind == "]" or kind == "}" then
      local open = opener(tokens, at)
      if open == nil then return nil end
      local callee = open - 1
      local before: Lexer.Kind = "$EOF$"
      if callee >= 1 then before = Lexer.kind(tokens, callee) end
      if before == "identifier" or before == ")" or before == "]" then
        at = callee
      elseif kind == ")" then
        return open
      else
        return nil
      end
    else
      return nil
    end
  end
  return nil
end

--- Returns the deepest node of `chunk` that holds token `token`.
local function innermost(chunk: Ast.Chunk, token: integer): Ast.Node
  local node: Ast.Node = chunk
  local descending = true
  while descending do
    local inside: mut {Ast.Node} = {}
    Ast.children(node, function(child: Ast.Node)
      if child.first <= token and token <= child.last then inside[1] = child end
    end)
    local child = inside[1]
    if child == nil then
      descending = false
    else
      node = child
    end
  end
  return node
end

--- Returns true if `name` starts with `prefix`, ignoring case.
local function matches(name: string, prefix: string): boolean
  -- A declaration the word names (`local function f|`) declares the placeholder.
  return name ~= PLACEHOLDER and name:sub(1, #prefix):lower() == prefix:lower()
end

--- Returns the token of `tokens` that holds byte `at`, or the first token after it, or the last token.
local function token_near(tokens: Lexer.Tokens, at: integer): integer
  local found = lines.token_before(tokens, at)
  if found > 0 and at < Lexer.offset(tokens, found) + Lexer.length(tokens, found) then
    return found
  end
  return math.min(found + 1, Lexer.count(tokens))
end

--- How often a text uses a name, a member (a name after `.` or `:`) and a module (the string of a `require`), by name.
local record Uses
  names: {string: integer}
  members: {string: integer}
  modules: {string: integer}
end

--- Returns the [`Uses`] in the text for `tokens`.
local function uses_of(tokens: Lexer.Tokens): Uses
  local names: mut {string: integer} = {}
  local members: mut {string: integer} = {}
  local modules: mut {string: integer} = {}
  for at = 1, Lexer.count(tokens) do
    local kind = Lexer.kind(tokens, at)
    if kind == "identifier" or kind == "keyword" then
      local text = Lexer.text(tokens, at)
      local before: Lexer.Kind = "$EOF$"
      if at > 1 then before = Lexer.kind(tokens, at - 1) end
      if before == "." or before == ":" then
        members[text] = (members[text] or 0) + 1
      elseif kind == "identifier" then
        -- A keyword that does not name a member is grammar, not a name in use.
        names[text] = (names[text] or 0) + 1
      end
    elseif kind == "string" and at > 2 and Lexer.text(tokens, at - 2) == "require" then
      local quoted = Lexer.text(tokens, at):match("^[\"'](.*)[\"']$")
      if quoted ~= nil then modules[quoted] = (modules[quoted] or 0) + 1 end
    end
  end
  return { names = names, members = members, modules = modules }
end

--- What one request reads.
local record Request
  options: completion.Options
  uses: Uses
  --- The position where completion was requested, stored on an incomplete item so it can be completed there.
  data: protocol.ResolveData
  --- Whether a function is inserted as a call with a placeholder for each parameter: the editor takes snippets and no `(`
  --- follows the cursor.
  call: boolean
  program: Declarations.Program
  outcome: Driver.Outcome
  checker: check.Checker
  --- The text being read.
  text: string
end

--- Returns the declaration that `t` is (or is an optional or union of), and whether it is used as a value (the table
--- of its functions).
local function receiver_of(t: Types.Type?): Types.Decl?, boolean
  if t == nil then return nil, false end
  if t.tag == "union" then
    for _, member in ipairs(t.members) do
      local decl, value = receiver_of(member)
      if decl ~= nil then return decl, value end
    end
    return nil, false
  end
  if t.tag == "named" then return t.decl, t.value end
  return nil, false
end

--- Returns true if `t` is a union of two or more non-`nil` types. The members of the first type are offered, but a
--- method call does not reach functions of its record ([`receiving`]), which are not members of every type in the
--- union.
local function united(t: Types.Type?): boolean
  if t == nil or t.tag ~= "union" then return false end
  local types = 0
  for _, member in ipairs(t.members) do
    if member.tag ~= "nil" then types = types + 1 end
  end
  return types > 1
end

--- Returns true if `t` is a function that takes a value of `decl` as its first parameter.
local function takes_first(t: Types.Type, decl: Types.Decl): boolean
  if t.tag ~= "fn" then return false end
  local first = t.params[1]
  return first ~= nil and first.type.tag == "named" and first.type.decl == decl
end

--- Returns the functions of record `decl`, by name, that a method call on a value of `decl` calls in the request's
--- module (`R.m(v)` for `v:m()`). Returns an empty table for a `decl` of another kind. A record value has no
--- metatable, so the call needs the record's table and a function that takes a value of the record first
--- ([`lang.check.members`]'s `receiving`). The caller must give precedence to names the value has on its own or from
--- an interface.
local function receiving(request: Request, decl: Types.Decl): {string: Types.Field}
  local out: mut {string: Types.Field} = {}
  local program = request.program
  if decl.kind ~= "record" or (decl.arity or 0) > 0 or
      not Declarations.reaches_table(program, request.outcome.module, decl) then
    return out
  end
  for name, field in pairs(program.statics[decl] or {}) do
    if takes_first(field.type, decl) then out[name] = field end
  end
  return out
end

--- Returns the members of `decl`, by name: those of its value (the table of its functions) if `value` is true, or
--- those of an instance of `decl` otherwise. Uses the checker's rules for what a member read finds ([`lang.check`]).
local function members_of(request: Request, decl: Types.Decl, value: boolean): {Member}
  local program = request.program
  local body = decl.body
  local out: mut {Member} = {}
  if body == nil then return out end
  local seen: mut {string: boolean} = {}
  local params = program.params[decl] or {}
  local function add(name: string, t: Types.Type?, method: boolean, names?: {string}, called?: boolean)
    if seen[name] == true then return end
    seen[name] = true
    out[#out + 1] = { name = name, type = t, method = method, called = called == true, row = nil,
      params = names or params[name] }
  end
  local absent = program.absent[decl] or {}
  for _, field in ipairs(body.fields) do
    -- A function field every value holds is not in the table of the functions.
    if not (value and (decl.kind == "class" or absent[field.name] == true)) then
      add(field.name, field.type, false)
    end
  end
  for _, method in ipairs(body.methods) do
    add(method.name, method.type, true)
  end
  local statics = program.statics[decl] or {}
  if value then
    for name, field in pairs(statics) do
      add(name, field.type, false)
    end
    if decl.kind == "enum" then
      for _, name in ipairs(body.values) do
        add(name, nil, false)
      end
    end
    for _, field in ipairs(Declarations.integer_enum_table(program.store, decl)) do
      add(field.name, field.type, false, field.params)
    end
  else
    for _, field in ipairs(Declarations.inherited(program.store, program.judge, decl)) do
      add(field.name, field.type, false)
    end
    -- The table of a class is the metatable of its values: a function there is a method of them.
    if decl.kind == "class" and (decl.arity or 0) == 0 then
      for name, field in pairs(statics) do
        if field.type.tag == "fn" then add(name, field.type, true) end
      end
    end
    for name, field in pairs(receiving(request, decl)) do
      add(name, field.type, true, field.params, true)
    end
  end
  table.sort(out, function(a: Member, b: Member): boolean return a.name < b.name end)
  return out
end

--- Returns the type of `name` at the request's token, its declaration, and whether it is used as a value. Looks up a
--- binding in `scope` first, then a standard library global.
local function head_of(request: Request, scope: {string: Scopes.Var}, name: string): Types.Type?, Types.Decl?, boolean
  local program = request.program
  local var = scope[name]
  if var ~= nil then
    local checked = request.outcome.checked
    local t: Types.Type? = nil
    if checked ~= nil then t = checked.vars[var.id] end
    local typed, value = receiver_of(t)
    if typed ~= nil then return t, typed, value end
    local lowered = request.outcome.lowered
    if lowered ~= nil then
      local entry = lowered.entries[var.id]
      if entry ~= nil and entry.decl ~= nil then return t, entry.decl, true end
    end
    if var.module ~= "" then
      local root = Report.root_of(program, var.module)
      if root ~= nil then return t, root, true end
    end
    return t, nil, false
  end
  local entry = program.globals[name]
  if entry ~= nil and entry.decl ~= nil then return nil, entry.decl, true end
  local overloads = program.values[name]
  if overloads ~= nil then
    local decl, value = receiver_of(overloads[1])
    return overloads[1], decl, value
  end
  return nil, nil, false
end

--- A typed receiver: its type if it has one, and the declaration its members are read from.
local record Typed
  type: Types.Type?
  decl: Types.Decl?
  value: boolean
end

--- What typing the receiver of a request reads.
local record Ground
  request: Request
  scope: {string: Scopes.Var}
  --- The tokens of the text the receiver was parsed from, and the offset to add to a byte in that text to find the
  --- byte in the checked text as written.
  tokens: Lexer.Tokens
  delta: integer
end

local function typed_of(t: Types.Type?): Typed
  local decl, value = receiver_of(t)
  return { type = t, decl = decl, value = value }
end

--- Returns `t` without `nil` if that leaves one type, or `t` otherwise.
local function stripped(t: Types.Type?): Types.Type?
  if t ~= nil and t.tag == "union" and #t.members == 1 then return t.members[1] end
  return t
end

--- Returns the first return type of a function of type `t`, or nil if `t` is not a function or returns no value.
local function returned(t: Types.Type?): Types.Type?
  local fn = stripped(t)
  if fn == nil or fn.tag ~= "fn" then return nil end
  local alt = fn.rets[1]
  if alt == nil then return nil end
  local first = alt.items[1]
  if first ~= nil then return first end
  return alt.tail
end

--- Returns the type the checker gave receiver expression `node`, with narrowing applied, or nil if it has none.
local function located(ground: Ground, node: Ast.Node): Types.Type?
  local from = Lexer.offset(ground.tokens, node.first) + ground.delta
  local to = Lexer.stop(ground.tokens, node.last) - 1 + ground.delta
  local outcome = ground.request.outcome
  local tokens = outcome.chunk.tokens
  local start, finish = Driver.read_byte(outcome, from), Driver.read_byte(outcome, to)
  if start == nil or finish == nil then return nil end
  local low, high = token_near(tokens, start), token_near(tokens, finish)
  if Lexer.offset(tokens, low) ~= start or Lexer.stop(tokens, high) - 1 ~= finish then
    return nil
  end
  -- The deepest node that spans those tokens and was typed.
  local found: Types.Type? = nil
  local at: Ast.Node = outcome.chunk
  local descending = true
  while descending do
    if at.first == low and at.last == high then found = outcome.types[at.id] or found end
    local inside: mut {Ast.Node} = {}
    Ast.children(at, function(child: Ast.Node)
      if child.first <= low and high <= child.last then inside[1] = child end
    end)
    local child = inside[1]
    if child == nil then
      descending = false
    else
      at = child
    end
  end
  -- A type name used as a value is `invalid` there: the declaration is read by name.
  if found ~= nil and found.tag == "invalid" then return nil end
  return found
end

--- Returns the typed member `name` of `base`, or nil if not found.
local function member_typed(request: Request, base: Typed, name: string): Typed?
  local t = stripped(base.type)
  if t ~= nil and t.tag == "map" then return typed_of(t.value) end
  if base.decl == nil then return nil end
  local found: Types.Type? = nil
  for _, member in ipairs(members_of(request, base.decl, base.value)) do
    if member.name == name then found = member.type end
  end
  if found == nil then return nil end
  return typed_of(found)
end

--- Returns the typed expression `node`: as the checker typed it if available, or from the declared types of its parts
--- otherwise. Returns nil if not known.
local function typed_node(ground: Ground, node: Ast.Node): Typed?
  local known = located(ground, node)
  if known ~= nil then return typed_of(known) end
  if node.kind == "String" then return typed_of(ground.request.program.store.string) end
  if node.kind == "Paren" then return typed_node(ground, node.inner) end
  if node.kind == "Name" then
    local t, decl, value = head_of(ground.request, ground.scope, node.text)
    return { type = t, decl = decl, value = value }
  end
  if node.kind == "Field" then
    local base = typed_node(ground, node.object)
    if base == nil then return nil end
    return member_typed(ground.request, base, node.name)
  end
  if node.kind == "Index" then
    local base = typed_node(ground, node.object)
    if base == nil then return nil end
    local t = stripped(base.type)
    if t ~= nil and t.tag == "array" then return typed_of(t.element) end
    if t ~= nil and t.tag == "map" then return typed_of(t.value) end
    return nil
  end
  if node.kind == "Call" then
    local callee = typed_node(ground, node.callee)
    if callee == nil then return nil end
    return typed_of(returned(callee.type))
  end
  if node.kind == "MethodCall" then
    local base = typed_node(ground, node.object)
    if base == nil then return nil end
    local method = member_typed(ground.request, base, node.name)
    if method == nil then return nil end
    return typed_of(returned(method.type))
  end
  return nil
end

--- Returns the prefix used in docs for a member of `decl`: "" for a module's own record, the path under it for a
--- nested declaration, or the declaration's name otherwise. Returns nil if the docs know no such owner.
local function symbol_prefix(program: Declarations.Program, decl: Types.Decl): string?
  local owner = Report.owner_of(program, decl)
  if owner ~= nil then return owner.path .. "." end
  local home = Report.home_of(program, decl)
  if home == nil then return nil end
  if home.path == "" then return "" end
  return home.path .. "."
end

--- Returns the docs for `members` of `decl` by name if `decl` is declared in a module other than `own`.
local function documented(request: Request, d: hover.Docs, decl: Types.Decl, members: {Member}): {string: Doc.Entry}
  local out: mut {string: Doc.Entry} = {}
  if decl.module == request.outcome.module or #members == 0 then return out end
  local prefix = symbol_prefix(request.program, decl)
  local view = hover.view(d)
  if prefix == nil or view == nil then return out end
  local symbols: mut {string} = {}
  for _, member in ipairs(members) do
    symbols[#symbols + 1] = prefix .. member.name
  end
  local found, _ = Doc.named_all(view, symbols)
  if found == nil then return out end
  for _, entry in ipairs(found) do
    if entry.module == decl.module and out[entry.symbol:sub(#prefix + 1)] == nil then
      out[entry.symbol:sub(#prefix + 1)] = entry
    end
  end
  return out
end

--- Returns the markup of `entry`'s text, or nil if it has none.
local function markup(entry: Doc.Entry?): protocol.MarkupContent?
  if entry == nil or entry.text == "" then return nil end
  return { kind = "markdown", value = link_text.untagged(entry.text) }
end

--- Returns the completion item kind for `member`.
local function member_kind(member: Member): integer
  if member.called == true then return METHOD end
  local row = member.row
  if row ~= nil then
    if row.kind == "value" then return ENUM_MEMBER end
    if row.kind == "method" then return METHOD end
    if row.kind == "function" or row.type:sub(1, 9) == "function(" then return FUNCTION end
    -- A field whose type is a name the tree cannot look up: the checker's type for it, an alias of a function included.
    local declared = member.type
    if declared ~= nil and declared.tag == "fn" then return FUNCTION end
    return FIELD
  end
  local t = member.type
  if t == nil then return ENUM_MEMBER end
  if member.method then return METHOD end
  if t.tag == "fn" then return FUNCTION end
  return FIELD
end

--- Returns the members of `decl` from its module's rows (including its listed interfaces): those of its value if
--- `value` is true, or those of an instance otherwise. Returns nil if the rows do not hold `decl` or a type it lists
--- ([`source.members`]). Each listed interface is the checker's declaration named by `is`, in this module or another
--- and with or without type arguments, whose rows are read in turn. A member's `type` comes from the checker if
--- `decl` holds a field of that name, which distinguishes a field whose type is a function alias from other fields.
--- Its row's type stays as written for `detail`. A member inherited through an interface listed with type arguments
--- takes the checker's type with the arguments substituted ([`Declarations.inherited`]) for its kind and `detail`,
--- because the rows hold the type parameter.
local function rows_of(request: Request, decl: Types.Decl, value: boolean, depth?: integer): {Member}?
  if (depth or 0) > 16 then return nil end
  local checker = request.checker
  local text: string? = nil
  if decl.module == request.outcome.module then text = request.text end
  local rows = source.members(checker.source, decl.module, check.open_files(checker), text)
  if rows == nil then return nil end
  local owner = rows[decl.name]
  local body = decl.body
  if owner == nil or owner.kind == "" or body == nil then return nil end
  local fields: mut {string: Types.Type} = {}
  for _, field in ipairs(body.fields) do
    fields[field.name] = field.type
  end
  local out: mut {Member} = {}
  local seen: mut {string: boolean} = {}
  for _, row in ipairs(owner.members) do
    local wanted = if value then row.scope ~= "instance" else row.scope ~= "value" end
    if wanted and seen[row.name] ~= true then
      seen[row.name] = true
      local declared: Types.Type? = nil
      if row.kind == "field" then declared = fields[row.name] end
      out[#out + 1] = { name = row.name, type = declared, method = row.kind == "method", row = row }
    end
  end
  if (owner.kind == "interface" or owner.kind == "record" or owner.kind == "class") and not value then
    -- The rows list the interfaces as written and the declaration as resolved: they are the same when they are as many.
    if #owner.supers ~= #body.supers then return nil end
    local generic = false
    for _, listed in ipairs(body.supers) do
      if listed.tag ~= "named" then return nil end
      if #listed.args > 0 then generic = true end
    end
    local put: mut {string: Types.Type} = {}
    if generic then
      local program = request.program
      for _, field in ipairs(Declarations.inherited(program.store, program.judge, decl)) do
        put[field.name] = field.type
      end
    end
    for _, listed in ipairs(body.supers) do
      if listed.tag ~= "named" then return nil end
      local inherited = rows_of(request, listed.decl, false, (depth or 0) + 1)
      if inherited == nil then return nil end
      for _, member in ipairs(inherited) do
        if seen[member.name] ~= true then
          seen[member.name] = true
          local substituted: Types.Type? = nil
          if #listed.args > 0 then substituted = put[member.name] end
          local row = member.row
          if substituted ~= nil and row ~= nil and row.kind == "field" then
            local copy: source.MemberRow = { name = row.name, kind = row.kind, scope = row.scope,
              type = Types.display(substituted), doc = row.doc }
            member = { name = member.name, type = substituted, method = false, row = copy }
          end
          out[#out + 1] = member
        end
      end
    end
    local called = receiving(request, decl)
    for _, row in ipairs(owner.members) do
      local field = called[row.name]
      if field ~= nil and row.kind == "function" and seen[row.name] ~= true then
        seen[row.name] = true
        out[#out + 1] = { name = row.name, type = field.type, method = true, called = true, row = row }
      end
    end
  end
  table.sort(out, function(a: Member, b: Member): boolean return a.name < b.name end)
  return out
end

--- Returns the parameter names in `written`, a function type as written (`function(self: P, a: T, b?: U): R`). Omits
--- the first parameter if the item is a `:` call and that parameter is `self`, or if `called` is true (a function
--- that takes the value first by any name). Returns nil if `written` is not a function type.
local function written_params(written: string, colon: boolean, called: boolean): {string}?
  local list = written:match("^function[^%(]*(%b())")
  if list == nil then return nil end
  local names: mut {string} = {}
  local depth = 0
  local start = 2
  local function add(to: integer)
    local name = list:sub(start, to):match("^%s*([%a_][%w_]*)%s*%??%s*:") or list:sub(start, to):match("^%s*([%a_][%w_]*)%s*$")
    if name ~= nil then names[#names + 1] = name end
  end
  for at = 2, #list - 1 do
    local c = list:sub(at, at)
    if c == "(" or c == "<" or c == "{" or c == "[" then
      depth = depth + 1
    elseif c == ")" or c == ">" or c == "}" or c == "]" then
      depth = depth - 1
    elseif c == "," and depth == 0 then
      add(at - 1)
      start = at + 1
    end
  end
  add(#list - 1)
  if colon and (called or names[1] == "self") then table.remove(names, 1) end
  return names
end

--- Returns true if placeholder token `at` of `tokens` is the name declared by a `function` statement
--- (`function Point.ori`), where a call is not written.
local function declaring(tokens: Lexer.Tokens, at: integer): boolean
  local back = at - 1
  while back >= 2 and (Lexer.kind(tokens, back) == "." or Lexer.kind(tokens, back) == ":") and
      Lexer.kind(tokens, back - 1) == "identifier" do
    back = back - 2
  end
  return back >= 1 and Lexer.kind(tokens, back) == "keyword" and Lexer.text(tokens, back) == "function"
end

--- Returns `text` escaped for a snippet, so `\`, `$` and `}` stand for themselves.
local function escaped(text: string): string
  return (text:gsub("[\\$}]", "\\%0"))
end

--- Returns the snippet text for a call to `name` with a placeholder for each parameter in `params`.
local function call_snippet(name: string, params: {string}): string
  if #params == 0 then return escaped(name) .. "($0)" end
  local parts: mut {string} = {}
  for at, param in ipairs(params) do
    parts[#parts + 1] = "${" .. tostring(at) .. ":" .. escaped(param) .. "}"
  end
  return escaped(name) .. "(" .. table.concat(parts, ", ") .. ")"
end
--- Returns the parameter names, in order, written on the function that `var` names: a `local function f(a: A, b: B)`
--- or a function literal bound by `local` (`local f = function(a: A, b: B)`), in parentheses or not. Returns nil if
--- `var` names neither. A function type does not carry parameter names: types are shared by digest, so the first
--- function's names would apply to every other function with that signature.
local function written_names(chunk: Ast.Chunk, var: Scopes.Var): {string}?
  local node: Ast.Node = chunk
  local found: Ast.Fn? = nil
  local descending = true
  while descending do
    if node.kind == "LocalFunction" and node.name.id == var.id then
      found = node.fn
    elseif node.kind == "Local" then
      for i, binding in ipairs(node.bindings) do
        local value = node.values[i]
        while value ~= nil and value.kind == "Paren" do
          value = value.inner
        end
        if binding.id == var.id and value ~= nil and value.kind == "FunctionLit" then
          found = value.fn
        end
      end
    end
    local inside: mut {Ast.Node} = {}
    Ast.children(node, function(child: Ast.Node)
      if child.first <= var.declared and var.declared <= child.last then inside[1] = child end
    end)
    local child = inside[1]
    if child == nil then
      descending = false
    else
      node = child
    end
  end
  if found == nil then return nil end
  local names: mut {string} = {}
  for _, p in ipairs(found.params) do
    local binding = p.name
    if not p.variadic then
      -- The parameter being typed has no name yet.
      if binding ~= nil and binding.name ~= PLACEHOLDER then
        names[#names + 1] = binding.name
      else
        names[#names + 1] = ""
      end
    end
  end
  return names
end

--- Returns the parameter names to use in a call to a function of type `t` that is not written, or nil if `t` is not a
--- function. Uses the name from `written` (the names the function's own declaration gives, from the first) if
--- present, or `arg1`, `arg2`, ... otherwise.
local function typed_params(t: Types.Type?, drop: boolean, written?: {string}): {string}?
  local fn = stripped(t)
  if fn == nil or fn.tag ~= "fn" then return nil end
  local names: mut {string} = {}
  local first = 1
  if drop then first = 2 end
  for n = first, #fn.params do
    local name = ""
    if written ~= nil then name = written[n] or "" end
    if name == "" then name = "arg" .. tostring(n - first + 1) end
    names[#names + 1] = name
  end
  return names
end

--- Appends to `out` the members offered after a separator. `text` means `decl` holds the functions of `string`, and
--- `several` means the receiver is a union of `decl` with other types ([`united`]).
local function member_items(request: Request, d: hover.Docs, decl: Types.Decl, value: boolean, context: Context,
                            out: mut {protocol.CompletionItem}, edit: protocol.Range, text?: boolean, several?: boolean)
  local tally = request.checker.source.tally
  local members = rows_of(request, decl, value)
  local from_rows = members ~= nil
  if members ~= nil then
    tally.member_rows = tally.member_rows + 1
  else
    -- The `string` functions come from the checker, not from any module's rows.
    if text ~= true then tally.member_declarations = tally.member_declarations + 1 end
    members = members_of(request, decl, value)
  end
  -- A function of `string` is a method of a string, which the checker reads as `s:upper()` ([`lang.check`]).
  if text == true then
    local methods: mut {Member} = {}
    for _, member in ipairs(members) do
      local t = member.type
      methods[#methods + 1] = { name = member.name, type = t, method = t ~= nil and t.tag == "fn", row = member.row,
        params = member.params }
    end
    members = methods
  end
  local wanted: mut {Member} = {}
  for _, member in ipairs(members) do
    -- A `:` selects only methods. A `.` excludes functions that can only be called with `:`.
    if matches(member.name, context.prefix) and
        (if context.method then member.method else member.called ~= true end) and
        not (member.called == true and several == true) and
        (request.options.only == nil or request.options.only == member.name) then
      wanted[#wanted + 1] = member
    end
  end
  -- Row documentation comes from the current text, not from the last build's docs database. A list that leaves
  -- documentation to `completionItem/resolve` does not query the docs database.
  local lazy = request.options.lazy and not from_rows
  local entries: {string: Doc.Entry} = {}
  if not from_rows and not lazy then entries = documented(request, d, decl, wanted) end
  for _, member in ipairs(wanted) do
    local entry = entries[member.name]
    local t = member.type
    local row = member.row
    local detail: string? = nil
    local documentation = markup(entry)
    if row ~= nil then
      if row.type ~= "" then detail = row.type end
      if row.doc ~= "" then
        documentation = { kind = "markdown", value = link_text.untagged(row.doc) }
      end
    elseif entry ~= nil and entry.signature ~= "" then
      detail = entry.signature
    elseif t ~= nil then
      detail = Types.display(t)
    end
    local kind = member_kind(member)
    local uses = math.min(request.uses.members[member.name] or 0, 99)
    local item: protocol.CompletionItem = { label = member.name, kind = kind, detail = detail,
      documentation = documentation, sortText = string.format("%02d%s", 99 - uses, member.name),
      textEdit = { range = edit, newText = member.name }, insertTextFormat = nil, data = nil }
    if lazy then item.data = request.data end
    -- A function called with `.` takes all its parameters. A method called with `:` omits `self`.
    if request.call and ((kind == FUNCTION and not context.method) or (kind == METHOD and context.method)) then
      local params: {string}? = nil
      if row ~= nil then
        params = written_params(row.type, context.method, member.called == true)
      elseif entry ~= nil and entry.signature ~= "" then
        params = written_params(entry.signature:gsub("^function%s+[%w_.:]*", "function"), context.method,
          member.called == true)
      end
      if params == nil then
        params = typed_params(t, context.method and member.method, member.params)
      end
      if params ~= nil then
        item.textEdit = { range = edit, newText = call_snippet(member.name, params) }
        item.insertTextFormat = 2
      end
    end
    out[#out + 1] = item
  end
end

--- Appends completion items to `out` for the types nested in `decl` (from [`Declarations.Program`]'s `entries`), by
--- name. These are declarations or aliases that a type position after `decl.` can name.
local function nested_items(request: Request, decl: Types.Decl, context: Context, out: mut {protocol.CompletionItem},
                            edit: protocol.Range)
  local found: mut {string: integer} = {}
  for _, entry in pairs(request.program.entries) do
    local names = entry.names
    if entry.module == decl.module and #names == #decl.names + 1 then
      local inside = true
      for at, name in ipairs(decl.names) do
        if names[at] ~= name then inside = false end
      end
      local own = names[#names]
      if inside and own ~= nil and matches(own, context.prefix) then
        local kind = STRUCT
        local made = entry.decl
        if made ~= nil then
          if made.kind == "class" then kind = CLASS end
          if made.kind == "interface" then kind = INTERFACE end
          if made.kind == "enum" then kind = ENUM end
        end
        found[own] = kind
      end
    end
  end
  local sorted: mut {string} = {}
  for name in pairs(found) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  for _, name in ipairs(sorted) do
    local kind = assert(found[name])
    out[#out + 1] = { label = name, kind = kind, detail = nil, documentation = nil, sortText = nil,
      textEdit = { range = edit, newText = name }, insertTextFormat = nil, data = nil }
  end
end

--- Returns the completion item kind for the binding `var` with type `t`.
local function var_kind(var: Scopes.Var, t: Types.Type?): integer
  local kind = var.kind
  if kind == "record" then return STRUCT end
  if kind == "class" then return CLASS end
  if kind == "interface" then return INTERFACE end
  if kind == "enum" then return ENUM end
  if kind == "alias" then return STRUCT end
  if kind == "typeparam" then return TYPE_PARAMETER end
  if kind == "import" or var.module ~= "" then return MODULE end
  if kind == "function" or (t ~= nil and t.tag == "fn") then return FUNCTION end
  return VARIABLE
end

--- Returns true if a binding in `space` can appear in a type position (when `types` is true) or a value position
--- (when `types` is false).
local function fits(space: Scopes.Space, types: boolean): boolean
  if space == "both" then return true end
  return (space == "type") == types
end

--- Appends completion items to `out` for names in `scope`, then standard library globals, that start with the typed
--- prefix.
local function name_items(request: Request, scope: {string: Scopes.Var}, types: boolean, context: Context,
                          out: mut {protocol.CompletionItem}, edit: protocol.Range)
  local checked = request.outcome.checked
  local names: mut {string} = {}
  for name in pairs(scope) do
    names[#names + 1] = name
  end
  table.sort(names)
  local program = request.program
  for _, name in ipairs(names) do
    local var = assert(scope[name])
    if matches(name, context.prefix) and fits(var.space, types) then
      local t: Types.Type? = nil
      if checked ~= nil then t = checked.vars[var.id] end
      local detail: string = var.kind
      if t ~= nil then detail = Types.display(t) end
      -- Ordered by nearest scope first, then by use count in the text (excluding the declaration), then by name.
      local used = math.min(math.max((request.uses.names[name] or 0) - 1, 0), 99)
      local kind = var_kind(var, t)
      local item: protocol.CompletionItem = { label = name, kind = kind, detail = detail, documentation = nil,
        sortText = string.format("0%02d%02d%s", 99 - math.min(var.depth, 99), 99 - used, name),
        textEdit = { range = edit, newText = name }, insertTextFormat = nil, data = nil }
      if request.call and kind == FUNCTION and not types then
        local params = typed_params(t, false, written_names(request.outcome.chunk, var))
        if params ~= nil then
          item.textEdit = { range = edit, newText = call_snippet(name, params) }
          item.insertTextFormat = 2
        end
      end
      out[#out + 1] = item
    end
  end
  local globals: mut {string} = {}
  if types then
    -- `Ordered`, `Numeric`, `Key` and `Some` are bounds written after `is`, not the type of any value.
    for name in pairs(Scopes.primitives) do
      if Scopes.bounds[name] ~= true then
        globals[#globals + 1] = name
      end
    end
    for name, entry in pairs(program.globals) do
      if entry.decl ~= nil then globals[#globals + 1] = name end
    end
  else
    for name in pairs(program.values) do
      globals[#globals + 1] = name
    end
    for name, entry in pairs(program.globals) do
      if entry.decl ~= nil then globals[#globals + 1] = name end
    end
  end
  table.sort(globals)
  local last = ""
  for _, name in ipairs(globals) do
    if name ~= last and scope[name] == nil and matches(name, context.prefix) then
      last = name
      local kind = VARIABLE
      local entry = program.globals[name]
      local overloads = program.values[name]
      if types then
        kind = CLASS
      elseif entry ~= nil and entry.decl ~= nil then
        kind = MODULE
      elseif overloads ~= nil and overloads[1] ~= nil and assert(overloads[1]).tag == "fn" then
        kind = FUNCTION
      end
      local used = math.min(request.uses.names[name] or 0, 99)
      local item: protocol.CompletionItem = { label = name, kind = kind, detail = nil, documentation = nil,
        sortText = string.format("1%02d%s", 99 - used, name), textEdit = { range = edit, newText = name },
        insertTextFormat = nil, data = nil }
      if request.call and kind == FUNCTION and overloads ~= nil then
        local params = typed_params(overloads[1], false, program.value_params[name])
        if params ~= nil then
          item.textEdit = { range = edit, newText = call_snippet(name, params) }
          item.insertTextFormat = 2
        end
      end
      out[#out + 1] = item
    end
  end
end

--- Appends completion items to `out` for modules that `require` can name and that start with the typed prefix, from
--- both the working database and the docs database.
local function module_items(checker: check.Checker, d: hover.Docs, uses: Uses, context: Context,
                            out: mut {protocol.CompletionItem}, edit: protocol.Range)
  local names: mut {string: boolean} = {}
  for name, listed in pairs(checker.source.modules) do
    if listed.kind ~= "test" and listed.kind ~= "example" then names[name] = true end
  end
  local view = hover.view(d)
  if view ~= nil then
    local index, _ = Doc.index(view)
    for _, summary in ipairs(index or {}) do
      names[summary.module] = true
    end
  end
  local sorted: mut {string} = {}
  for name in pairs(names) do
    if matches(name, context.prefix) then sorted[#sorted + 1] = name end
  end
  table.sort(sorted)
  -- Modules already required in the text come first.
  for _, name in ipairs(sorted) do
    local used = math.min(uses.modules[name] or 0, 99)
    local order = string.format("%02d%s", 99 - used, name)
    out[#out + 1] = { label = name, kind = MODULE, detail = nil, documentation = nil, sortText = order,
      textEdit = { range = edit, newText = name }, insertTextFormat = nil, data = nil }
  end
end

--- Returns the typed part of a module name if `before` ends inside a `require(` string, or nil otherwise.
local function required(before: string): string?
  local quote, wanted = before:match("require%s*%(?%s*([\"'])([%w_%.%-]*)$")
  if quote == nil then return nil end
  return wanted
end

--- Parses the receiver of the separator at token `sep` in `tokens` (from `text`) by itself. Returns the node, its
--- tokens and the offset to add to map byte offsets in those tokens into `text`. Returns nil if no receiver ends
--- there.
local function receiver_at(document: check.Document, text: string, tokens: Lexer.Tokens, sep: integer, types: boolean):
    Ast.Exp?, Lexer.Tokens?, integer
  local first = receiver_start(tokens, sep - 1, types)
  if first == nil then return nil, nil, 0 end
  local from = Lexer.offset(tokens, first)
  local small = HEAD .. text:sub(from, Lexer.offset(tokens, sep) - 1) .. Lexer.text(tokens, sep) .. PLACEHOLDER
  local dialect: Ast.Dialect = "tl"
  if document.name:match("%.d%.tl$") ~= nil then dialect = "decl" end
  local chunk = Driver.parse(Driver.source(document.name, document.name, small, dialect)).chunk
  local stat = chunk.body.stats[1]
  if stat == nil or stat.kind ~= "Local" then return nil, nil, 0 end
  local value = stat.values[1]
  if value == nil then return nil, nil, 0 end
  if value.kind == "Field" or value.kind == "MethodCall" then
    return value.object, chunk.tokens, from - 1 - #HEAD
  end
  return nil, nil, 0
end

--- Returns the text to check in place of `spliced` (which has a placeholder for the word being typed) and the number
--- of bytes inserted before the cursor. [`check.probe`] checks text that does not parse as far as the parser recovers
--- it, but a receiver alone on a line (`p.`, not a statement) recovers no expression, so this wraps it as the value
--- of a statement ([`HEAD`]). `tokens` are the tokens of `spliced`, `at` is the placeholder token, `sep` is the kind
--- of the token before it, and `node` is the node containing it.
local function probe_text(spliced: string, tokens: Lexer.Tokens, at: integer, sep: Lexer.Kind,
                          node: Ast.Node): string, integer
  if node.kind ~= "Error" or (sep ~= "." and sep ~= ":") then return spliced, 0 end
  local first = receiver_start(tokens, at - 2, false)
  if first == nil then return spliced, 0 end
  local from = Lexer.offset(tokens, first)
  return spliced:sub(1, from - 1) .. HEAD .. spliced:sub(from), #HEAD
end

--- Returns the detail and documentation from the docs database omitted from the completion item `label` that
--- [`completion.at`] returned at the position in `data` for `document`. Returns an item with nil detail and
--- documentation if no matching item exists at that position.
function completion.resolve(checker: check.Checker, d: hover.Docs, document: check.Document, label: string,
                            data: protocol.ResolveData, encoding: string, given: completion.Options):
    protocol.ResolvedItem
  if data.hash ~= check.hash(document) then
    return { label = label, detail = nil, documentation = nil }
  end
  local options: completion.Options = { uri = given.uri, snippets = false, lazy = false, only = label }
  local listed = completion.at(checker, d, document, { line = data.line, character = data.character }, encoding, options)
  if listed ~= nil then
    for _, item in ipairs(listed.items) do
      if item.label == label then
        return { label = label, detail = item.detail, documentation = item.documentation }
      end
    end
  end
  return { label = label, detail = nil, documentation = nil }
end

--- Returns the completions at `where` in `document`, with character offsets in `encoding` units. Returns nil if
--- `document` has no line at `where`. An empty list means nothing can be typed or nothing is known at that position.
function completion.at(checker: check.Checker, d: hover.Docs, document: check.Document, where: protocol.Position,
                       encoding: string, given?: completion.Options): protocol.CompletionList?
  local options: completion.Options = given or { uri = document.uri, snippets = false, lazy = false, only = nil }
  local split = lines.lines_of(document.text)
  local line = split.texts[where.line + 1]
  local start = split.starts[where.line + 1]
  if line == nil or start == nil then return nil end
  local byte = lines.byte_of(line, where.character, encoding)
  local before = line:sub(1, byte - 1)
  local out: mut {protocol.CompletionItem} = {}
  -- The byte offset in the text that the cursor sits before.
  local cursor = start + byte - 1
  local prefix = before:match("[%a_][%w_]*$") or ""
  -- Replaces the word being typed (including any suffix after the cursor) with a placeholder name so the parser
  -- recovers a tree. Lexes once for both the cursor position and the tree.
  local rest = line:sub(byte):match("^[%w_]*") or ""
  local spliced = document.text:sub(1, cursor - 1 - #prefix) .. PLACEHOLDER .. document.text:sub(cursor + #rest)
  local dialect: Ast.Dialect = "tl"
  if document.name:match("%.d%.tl$") ~= nil then dialect = "decl" end
  local parsed = Driver.parse(Driver.source(document.name, document.name, spliced, dialect))
  local chunk = parsed.chunk
  local tokens = chunk.tokens
  local state = lexical(tokens, cursor - #prefix + #PLACEHOLDER)
  if state == "comment" or state == "string" then return { isIncomplete = false, items = out } end
  local context: Context = { what = "names", prefix = prefix, start = byte - #prefix, method = false, types = false }
  local wanted = required(before)
  if wanted ~= nil and state == "quoted" then
    context.what = "modules"
    context.prefix = wanted
    context.start = #before - #wanted + 1
  elseif state == "quoted" then
    return { isIncomplete = false, items = out }
  end
  -- Do not insert a call snippet if a call already follows the name.
  local continues = line:sub(byte + #rest):match("^%s*%(") ~= nil
  local edit = protocol.range(lines.position(split, start + context.start - 1, encoding),
    lines.position(split, start + byte - 1, encoding))
  if context.what == "modules" then
    module_items(checker, d, uses_of(tokens), context, out, edit)
    return { isIncomplete = false, items = out }
  end
  local at = token_near(tokens, cursor - #prefix)
  local placed = Lexer.text(tokens, at) == PLACEHOLDER and Lexer.offset(tokens, at) == cursor - #prefix
  local node: Ast.Node = chunk
  local sep: Lexer.Kind = "$EOF$"
  -- The word continues a number (`12`), which cannot form a name.
  if not placed then return { isIncomplete = false, items = out } end
  node = innermost(chunk, at)
  if at > 1 then sep = Lexer.kind(tokens, at - 1) end
  -- The checker reading, the text it checked, and the number of bytes inserted before the cursor.
  local reading, read, shift = check.read(checker, document), document.text, 0
  local place = cursor - 1
  if reading == nil then
    read, shift = probe_text(spliced, tokens, at, sep, node)
    reading = check.probe(checker, document, read)
    -- The placeholder is where the word is, so the cursor is at its start.
    place = cursor - #prefix + shift
  end
  if reading == nil then return { isIncomplete = false, items = out } end
  local outcome = reading.outcome
  local seen = Driver.read_byte(outcome, math.max(place, 1))
  if seen == nil then return { isIncomplete = false, items = out } end
  local token = token_near(outcome.chunk.tokens, seen)
  local request: Request = { options = options, uses = uses_of(tokens),
    call = options.snippets and not continues and not declaring(tokens, at),
    data = { uri = document.uri, line = where.line, character = where.character, hash = check.hash(document) },
    program = reading.program,
    outcome = outcome, checker = checker, text = read }
  local scope = Scopes.in_scope(outcome.scoped, token)
  if node.kind == "TypeName" and #node.path == 1 and node.path[1] == PLACEHOLDER then
    name_items(request, scope, true, context, out, edit)
  elseif sep == "." or sep == ":" then
    context.what = "members"
    context.method = sep == ":"
    context.types = node.kind == "TypeName"
    local receiver, small, delta = receiver_at(document, spliced, tokens, at - 1, context.types)
    if receiver ~= nil and small ~= nil then
      local ground: Ground = { request = request, scope = scope, tokens = small, delta = delta + shift }
      local typed = typed_node(ground, receiver)
      if typed ~= nil and typed.decl ~= nil then
        if context.types then
          nested_items(request, typed.decl, context, out, edit)
        else
          member_items(request, d, typed.decl, typed.value, context, out, edit, false, united(typed.type))
        end
      end
      -- Strings and enum values (named strings) have the `string` functions as methods.
      if typed ~= nil and not context.types then
        local held = stripped(typed.type)
        local text = held ~= nil and held.tag == "string"
        if typed.decl ~= nil and typed.decl.kind == "enum" and not typed.value then text = true end
        local library = reading.program.globals["string"]
        local decl: Types.Decl? = nil
        if library ~= nil then decl = library.decl end
        if text and decl ~= nil then
          member_items(request, d, decl, false, context, out, edit, true)
        end
      end
    end
  else
    name_items(request, scope, false, context, out, edit)
  end
  return { isIncomplete = false, items = out }
end

return completion
