--- Go to definition for `cosmic lsp` ([`internal.build.lsp.session`]). Finds where the name under the cursor is
--- declared using the checker's report of the document ([`check.read`]: its tree, its scopes and the type of each
--- node).
---
--- What it finds:
---
--- - A name referring to a local, parameter, function or type in the document: where that binding is declared.
--- - A type path ([`Stream.Reader`]) at its last name: the declaration of that type in its declaring module.
--- - A field, method or enum value (`shapes.sides`, `r:area()`, `{ sides = 3 }`, `Color.red`): where the object's
---   type (or an interface it lists) declares it, or the `function R.f()` that adds it, in the module that declares
---   the type.
--- - A name declared where it stands (a binding, or the name in `function R.f`): itself.
---
--- Nothing is found when the report lacks the declaration:
---
--- - a global declared by the standard library
--- - a name the checker left unresolved
--- - a module that the working database does not list and the binary carries no places for
--- - a template
--- - text that does not parse
--- - a document that requires a module the build refuses (an import cycle or a missing module)
---
--- Lowering names a type declared inside a function body as its module, `@`, and its node id, so a same-named type in
--- another function is distinct. Its members are looked up in that node alone ([`internal.build.syntax_places`]'s
--- `within`) within the declaring document.
---
--- When another module has a type named that way, it can only be a repeated top-level name (a tree holding a
--- `shadows` ceiling). No value of a function-local type leaves its body: a function declares its return type, fields
--- and parameters cannot name the type, and `any` takes no typed value (tested in [`lang.check_refused_test`]). Its
--- members are looked up by parsing the text served to the checker for that module ([`source.served`]), locating the
--- node with that id, and mapping it into the module's file.
---
--- A place in another module is looked up by symbol in the staged `places` for that module's file ([`source.places`])
--- and mapped to the module's written text. The checker is served a stub whose positions do not match the file; only
--- an open document that differs from the staged file is parsed.
---
--- A module generated from another file (such as syscall modules from `core/*.h`) resolves into that source file
--- using its `-- line` map. If that source file is open, the generator runs on its open text to produce the line map.
---
--- A symbol in the binary's own `cosmic.*` modules, which a project's working database does not list, is looked up in
--- the places the tool carries ([`source.places`]). Because the binary has no source tree to point to, its location
--- is a file written below the build directory holding the module's text, or the header it was generated from
--- ([`source.extracted`]).
---
--- A place in the current document is found in the rewritten text the checker read and mapped back to the document's
--- own text ([`Driver.read_byte`], [`Driver.placed`]).

local Ast = require("lang.ast")
local Driver = require("lang.driver")
local Lexer = require("lang.lexer")
local Node = require("lang.syntax_node")
local Places = require("internal.build.syntax_places")
local Report = require("lang.syntax_report")
local Types = require("lang.types")
local check = require("internal.build.lsp.check")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")
local source = require("internal.build.lsp.source")

local record definition
  --- A module's text and URI, which its sites refer to.
  record Place
    module: string
    --- The original text: the open document's text, or the module's file.
    original: string
    uri: string
  end

  --- Where a name is declared: a span of `length` bytes starting at byte `offset` in `place`'s text.
  record Site
    place: Place
    offset: integer
    length: integer
    --- The range, when known without `place`'s text: a `plain` place ([`internal.build.syntax_places`]) whose
    --- character offset is its column minus one in either encoding.
    range?: protocol.Range
  end

  --- What one request reads.
  record Request
    checker: check.Checker
    outcome: Driver.Outcome
    here: Place
    encoding: string
    --- The first place of each symbol declared in the document, cached on demand.
    mut own?: {string:Places.Found}
    --- The first place of each symbol for a type declared inside a function body or `do` block, keyed by node id and
    --- cached on demand.
    mut nested?: {integer:{string:Places.Found}}
  end
end

local type Site = definition.Site
local type Request = definition.Request

local base_of <const> = Ast.base

--- Returns the site for `token` in the chunk read by the document's check.
local function site_of_token(request: Request, token: integer): Site
  local tokens = request.outcome.chunk.tokens
  local at = Driver.placed(request.outcome, Lexer.offset(tokens, token), Lexer.length(tokens, token))
  return { place = request.here, offset = at.offset, length = at.length }
end

--- Returns the site for `spot` in `module`, whose places are in `placed` ([`source.places`]).
local function spot_site(request: Request, module: string, placed: source.Placed, spot: source.Spot): Site?
  local checker = request.checker
  local uri: string
  if placed.carried ~= nil then
    local extracted = source.extracted(checker.source, placed)
    if extracted == nil then return nil end
    uri = protocol.uri_of(extracted)
  else
    uri = protocol.uri_of(checker.root .. "/" .. placed.file)
    local opened = checker.open[placed.file]
    if opened ~= nil then uri = opened.uri end
  end
  if spot.plain then
    local character = spot.column - 1
    local range = protocol.range({ line = spot.line - 1, character = character },
      { line = spot.line - 1, character = character + spot.length })
    return { place = { module = module, original = "", uri = uri }, offset = 0, length = spot.length,
      range = range }
  end
  local text = placed.text()
  if text == nil then return nil end
  local start = lines.checker_starts(text)[spot.line]
  if start == nil then return nil end
  return { place = { module = module, original = text, uri = uri },
    offset = start + spot.column - 1, length = spot.length }
end

--- Returns the site where the type at node `id` in another module `home` declares `symbol` (relative to the type's
--- own name). Lowering named the node by `id` in the text served to the checker for `home` ([`source.served`]), whose
--- stub keeps the file's token positions, so this parses that text and maps the result into the file via
--- [`source.places`]. Returns nil if `home` is not served, is a template (whose Teal has different positions), is
--- generated from another file, or declares no such type there.
local function elsewhere(request: Request, home: string, id: integer, symbol: string): Site?
  local checker = request.checker
  -- A generated module is served as generated text, whose positions do not match its file.
  local listed = checker.source.modules[home]
  if listed == nil or listed.origin ~= "tree" then return nil end
  local open = check.open_files(checker)
  local served = source.served(checker.source, home, open, true)
  if served == nil or served.file:match("%.tmpl$") ~= nil then return nil end
  local chunk, _ = Node.parse(served.text, served.file)
  if chunk == nil then return nil end
  for _, found in ipairs(Places.within(chunk, id)) do
    if found.symbol == symbol then
      local placed = source.places(checker.source, home, open)
      if placed == nil then return nil end
      return spot_site(request, home, placed,
        { line = found.line, column = found.column, length = found.length, plain = false })
    end
  end
  return nil
end

--- Returns the site where `module` declares `symbol` ([`internal.build.syntax_places`]). Looks in the document's own
--- tree if `module` is the document's module, otherwise in the module file's places ([`source.places`]). Returns nil
--- if `module` does not declare `symbol` or is not listed in the working database.
local function place_of(request: Request, module: string, symbol: string): Site?
  -- A type declared where no other module can name it is named by its module, `@`, and its node id
  -- ([`lang.declarations`]).
  local home, id = module:match("^(.*)@(%d+)$")
  if home ~= nil and id ~= nil then
    local number = math.tointeger(id) or 0
    if home ~= request.here.module then return elsewhere(request, home, number, symbol) end
    local nodes: mut {integer:{string:Places.Found}} = {}
    for key, kept in pairs(request.nested or {}) do
      nodes[key] = kept
    end
    local table_of = nodes[number]
    if table_of == nil then
      local built: mut {string:Places.Found} = {}
      for _, found in ipairs(Places.within(request.outcome.chunk, number)) do
        if built[found.symbol] == nil then built[found.symbol] = found end
      end
      table_of = built
      nodes[number] = built
      request.nested = nodes
    end
    local found = table_of[symbol]
    if found == nil then return nil end
    return site_of_token(request, found.token)
  end
  if module == request.here.module then
    local own = request.own
    if own == nil then
      local built: mut {string:Places.Found} = {}
      for _, found in ipairs(Places.found(request.outcome.chunk)) do
        if built[found.symbol] == nil then built[found.symbol] = found end
      end
      own = built
      request.own = built
    end
    local found = own[symbol]
    if found == nil then return nil end
    return site_of_token(request, found.token)
  end
  local checker = request.checker
  local placed = source.places(checker.source, module, check.open_files(checker))
  if placed == nil then return nil end
  local spot = placed.spots[symbol]
  if spot == nil then return nil end
  return spot_site(request, module, placed, spot)
end

--- Returns the site where the type `decl` is declared.
local function decl_site(request: Request, decl: Types.Decl): Site?
  return place_of(request, decl.module, decl.name)
end

--- Returns where the field or method `name` of type `decl` is declared: in `decl`, in an interface it lists that
--- declares `name`, or by a `function R.f()` statement in either module. For a member of an integer enum, returns
--- where the enum names it.
local function member_site(request: Request, decl: Types.Decl, name: string): Site?
  local owner = decl
  if not Report.has_member(decl, name) then owner = Report.declaring(decl, name) or decl end
  return place_of(request, owner.module, owner.name .. "." .. name)
end

--- Returns the declaration of type `t`, or of the type `t` is an optional of.
local function decl_of_type(t: Types.Type?): Types.Decl?
  if t == nil then return nil end
  if t.tag == "union" then
    for _, member in ipairs(t.members) do
      local found = Report.decl_of(member)
      if found ~= nil then return found end
    end
    return nil
  end
  return Report.decl_of(t)
end

--- Returns the nodes of `chunk` that contain token `tok`, from `chunk` first to the innermost node last.
local function chain(chunk: Ast.Chunk, tok: integer): {Ast.Node}
  local out: mut {Ast.Node} = { chunk }
  local current: Ast.Node = chunk
  while true do
    local inside: mut {Ast.Node} = {}
    Ast.children(current, function(child: Ast.Node)
      local base = base_of(child)
      if #inside == 0 and base.first <= tok and tok <= base.last then inside[1] = child end
    end)
    local next_node = inside[1]
    if next_node == nil then return out end
    out[#out + 1] = next_node
    current = next_node
  end
end

--- Returns the tokens containing `next_byte` and then `last_byte` in the checker's text. `next_byte` is the byte the
--- cursor is before and `last_byte` is the byte the cursor is after; either is nil if the checker's text has no byte
--- there.
local function tokens_at(tokens: Lexer.Tokens, next_byte: integer?, last_byte: integer?): {integer}
  local out: mut {integer} = {}
  --- Returns the last token that starts at or before `at`, if `at` is one of its bytes.
  local function holding(at: integer?): integer?
    if at == nil then return nil end
    local found = lines.token_before(tokens, at)
    if found == 0 or at >= Lexer.offset(tokens, found) + Lexer.length(tokens, found) then
      return nil
    end
    return found
  end
  local here = holding(next_byte)
  if here ~= nil then out[#out + 1] = here end
  local before = holding(last_byte)
  if before ~= nil and before ~= here then out[#out + 1] = before end
  return out
end

--- Returns where the name at token `tok` of the document is declared.
local function target(request: Request, tok: integer): Site?
  local outcome = request.outcome
  local checked = outcome.checked
  if checked == nil then return nil end
  local types = checked.types
  local nodes = chain(outcome.chunk, tok)
  local leaf = nodes[#nodes]
  local parent = nodes[#nodes - 1]
  if leaf == nil then return nil end
  local scoped = outcome.scoped
  --- Returns the binding that node `id` refers to, if the scopes resolved it.
  local function declaration(id: integer): Site?
    local var_id = scoped.resolved[id]
    if var_id == nil then return nil end
    local var = scoped.vars[var_id]
    if var == nil then return nil end
    return site_of_token(request, var.declared)
  end
  if leaf.kind == "Name" then
    local found = declaration(leaf.id)
    if found ~= nil then return found end
    -- In `function R.f()`, names after the first are declared where they appear.
    if parent ~= nil and parent.kind == "Function" and parent.path[1] ~= leaf then
      return site_of_token(request, leaf.first)
    end
    return nil
  elseif leaf.kind == "Binding" then
    return site_of_token(request, leaf.first)
  elseif leaf.kind == "TypeName" then
    local offset = tok - leaf.first
    local index = offset // 2 + 1
    if offset % 2 ~= 0 or index > #leaf.path then return nil end
    if index == 1 then
      local found = declaration(leaf.id)
      if found ~= nil then return found end
    end
    if index == #leaf.path then
      local decl = decl_of_type(types[leaf.id])
      if decl ~= nil then return decl_site(request, decl) end
    end
    return nil
  elseif leaf.kind == "Field" and tok == leaf.last then
    local decl = decl_of_type(types[leaf.object.id])
    if decl == nil then return nil end
    return member_site(request, decl, leaf.name)
  elseif leaf.kind == "MethodCall" and tok == leaf.object.last + 2 then
    local decl = decl_of_type(types[leaf.object.id])
    if decl == nil then return nil end
    return member_site(request, decl, leaf.name)
  elseif leaf.kind == "String" then
    -- The report stores the enum type that a string literal was read as.
    local decl = decl_of_type(types[leaf.id])
    if decl == nil or decl.kind ~= "enum" then return nil end
    return place_of(request, decl.module, decl.name .. "." .. leaf.value)
  elseif leaf.kind == "Named" and tok == leaf.first and parent ~= nil and parent.kind == "Table" then
    local decl = decl_of_type(types[parent.id])
    if decl == nil then return nil end
    return member_site(request, decl, leaf.name)
  end
  return nil
end

--- Returns the range of `site` in the session's encoding units, in the user's text.
local function range_of(request: Request, site: Site): protocol.Range
  if site.range ~= nil then return site.range end
  local place = site.place
  local first = site.offset
  local last = first + math.max(site.length, 1) - 1
  local split = lines.lines_of(place.original)
  return protocol.range(
    lines.position(split, first, request.encoding),
    lines.position(split, last + 1, request.encoding))
end

--- Returns the declaration location of the name at `where` in `document`, with character offsets in `encoding` units.
--- Returns nil if the report has no declaration for it.
function definition.at(checker: check.Checker, document: check.Document, where: protocol.Position,
                       encoding: string): protocol.Location?
  local reading = check.read(checker, document)
  if reading == nil then return nil end
  local split = lines.lines_of(document.text)
  local line = split.texts[where.line + 1]
  local start = split.starts[where.line + 1]
  if line == nil or start == nil then return nil end
  local outcome = reading.outcome
  local offset = start + lines.byte_of(line, where.character, encoding) - 1
  local request: Request = {
    checker = checker, outcome = outcome, encoding = encoding,
    here = { module = outcome.module, original = document.text, uri = document.uri },
  }
  for _, tok in ipairs(tokens_at(outcome.chunk.tokens, Driver.read_byte(outcome, offset), Driver.read_byte(outcome, offset - 1))) do
    local site = target(request, tok)
    if site ~= nil then return { uri = site.place.uri, range = range_of(request, site) } end
  end
  return nil
end

return definition
