--- Computes a digest of the part of a source file's text that the checks of files requiring it read. The digest
--- includes the file's tokens, each token's column, whether each token begins a line, its lexical errors, and the
--- modules it requires in order (including those inside function bodies). It excludes comments, line numbers, the
--- number of blank lines between tokens, and the tokens inside function bodies.
---
--- A compile ([`internal.build.plans`]) is keyed by the file's own text and this digest of every module it requires.
--- A check reads only a required module's types, which come from its tokens. Of two tokens, the parser asks only
--- whether they are on the same line and, when recovering from a syntax error, how far each is indented. No check
--- reads a comment or a line number from another file (an error is always the file's own, at its own place). So
--- editing a comment or the blank lines between statements changes no result for a requiring file, and leaves the
--- digest unchanged. The same holds for an edit inside a function body: another module reads only what lowering
--- declared, and a function body never adds to those declarations ([`in_bodies`]). So editing a function body low in
--- the tree checks that file again, not every file above it.
---
--- Each token is recorded by its kind, its bytes (including a string's quotes and a long string's brackets), its
--- column, and whether it is the first token on its line, so moving a token on its line, joining two lines, or
--- breaking a line changes the digest. Each lexical error is recorded by its code, message, and fix, so a long
--- comment (which the grammar refuses and the lexer check counts) is recorded for what it is.
local Ast = require("lang.ast")
local Digests = require("internal.cosmic.digests")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")

local record ShapeKey
  --- Returns the digest of the source `text` for the file `name`.
  digest: function(text: string, name: string): string
  --- Returns the digest of a source that parsed with no errors, from its tree `chunk`, matching [`digest`] on its
  --- text.
  parsed: function(chunk: Ast.Chunk): string
  --- Returns what the source of `chunk` reads from the modules it requires, along with its *parts*, so modules that
  --- require it can be keyed by the parts they read ([`internal.build.compile_reads`] reads this text). Each line has
  --- tab-separated fields:
  ---
  --- - `u`, followed by each read of the whole source (including function bodies): `module member` when a module's
  ---   member is read by name (including a template stage written in a call), and `module *` when the module is used
  ---   in any other way.
  --- - `r` if the source returns a record declared at its top level (whose members are parts read one by one), or `w`
  ---   if it returns anything else (which is read whole).
  --- - a part: `p`, its names, its digest (its tokens, plus for each name it writes the module it is bound to and
  ---   where and in which scopes it is declared), the names it writes that belong to parts of this source (`*` if the
  ---   returned record is used as more than a prefix), and its reads in the same form as `u`. The first part has no
  ---   name and is read with any other part.
  ---
  --- Returns "" if a required module has a name containing a space or a control byte, which a line cannot hold.
  reads: function(chunk: Ast.Chunk): string
  --- Returns [`ShapeKey.reads`] for the source `text` of the file `name`, or "" if it does not parse.
  reads_of: function(text: string, name: string): string
end

--- Returns a set of token indices in `chunk` that lie inside a function body, or nil if the source did not parse.
--- Files that require a module read only what lowering declares for it ([`lang.declarations`]): its declarations and
--- the annotations outside function bodies, never a body. A driver keeps a module's declarations and drops its syntax
--- ([`lang.driver`]), so no check of another module reaches a statement inside a function body. A body's own types
--- (`local record` inside a function) are declared under a name that no other module can write.
local function in_bodies(chunk: Ast.Chunk): {integer: boolean}
  local inside: mut {integer: boolean} = {}
  local function visit(node: Ast.Node): boolean
    if (node.kind == "Fn") then
      local body = node.body
      for i = body.first, body.last do
        inside[i] = true
      end
      -- Its parameters and returns are read; its body is not, nor anything nested in it.
      for _, p in ipairs(node.params) do
        Ast.walk(p, visit)
      end
      local rets = node.rets
      if rets ~= nil then Ast.walk(rets, visit) end
      return false
    end
    return true
  end
  Ast.walk(chunk, visit)
  return inside
end

--- Returns token `i` of `tokens` formatted for a digest: its kind, whether it begins a line, its column, and its
--- bytes. `ended` is the last line of the previous token.
local function spelled(tokens: Lexer.Tokens, i: integer, ended: integer): string
  local bytes = Lexer.text(tokens, i)
  return Lexer.kind(tokens, i) .. (if Lexer.y(tokens, i) > ended then " n " else " s " end) .. tostring(Lexer.x(tokens, i)) ..
    " " .. tostring(#bytes) .. ":" .. bytes
end

--- Returns the digest of `tokens` (excluding indices in `skipped`), the required modules `requires` in order, and the
--- lexical errors `errors`.
local function digest_of(tokens: Lexer.Tokens, skipped: {integer: boolean}, requires: {Ast.Require},
                         errors: {Lexer.Error}): string
  local parts: mut {string} = { "shape 2" }
  -- The last line of the previous token: a token on a later line begins a line.
  local ended = 0
  for i = 1, Lexer.count(tokens) do
    if skipped[i] ~= true then
      parts[#parts + 1] = spelled(tokens, i, ended)
    end
    ended = Lexer.yend(tokens, i)
  end
  -- Include every required module, including those in function bodies: which modules require one another decides what
  -- is lowered together.
  for _, r in ipairs(requires) do
    parts[#parts + 1] = "requires " .. r.module
  end
  for _, e in ipairs(errors) do
    parts[#parts + 1] = "error " .. e.code .. "\0" .. e.msg .. "\0" .. e.fix
  end
  return Digests.hex_sha256(table.concat(parts, "\n"))
end

function ShapeKey.digest(text: string, name: string): string
  local lexed = Lexer.lex(text, name)
  local parsed = Parser.parse(lexed, name, "tl")
  -- If the source does not parse, include every token: which tokens lie in a function body is not known.
  local skipped: {integer: boolean} = if #parsed.errors == 0 then in_bodies(parsed.chunk) else {} end
  return digest_of(lexed.tokens, skipped, parsed.chunk.requires, lexed.errors)
end

function ShapeKey.parsed(chunk: Ast.Chunk): string
  return digest_of(chunk.tokens, in_bodies(chunk), chunk.requires, {})
end

--- The calls the build completes from a record's declaration ([`lang.syntax_record_splices`]). They name the record
--- in a string, and what is written for it may use any member and any alias of the modules the source requires.
local COMPLETED <const>: {string: boolean} = { record_of = true, message_of = true, enum_of = true }

--- A set of words, listed in order.
local record Words
  held: mut {string: boolean}
end

local function listed(words: Words, between: string): string
  local out: mut {string} = {}
  for word in pairs(words.held) do
    out[#out + 1] = word
  end
  table.sort(out)
  return table.concat(out, between)
end

--- What the names of a source are bound to by its requires.
local record Bound
  --- The modules each name is bound to anywhere in the source (two functions may each bind the same name).
  modules: mut {string: mut {string}}
  --- Binding token indices, mapped to their binding kind: each required name maps to its module and whether it is
  --- bound as a `type` (which makes a function that takes a template of it no taker, [`lang.template_lower`]) or a
  --- `value`; the returned record's name at its declaration maps to "". None of these tokens is a use of the name.
  at: mut {integer: string}
  --- The module of each `require` that binds no name of its own, by the id of its node.
  unbound: mut {integer: string}
end

local function bound_of(chunk: Ast.Chunk): Bound
  local out: Bound = { modules = {}, at = {}, unbound = {} }
  for _, r in ipairs(chunk.requires) do
    out.unbound[r.node] = r.module
  end
  local function bind(name: Ast.Binding, node: integer, form: string)
    local module = out.unbound[node]
    if module == nil then return end
    out.unbound[node] = nil
    out.at[name.first] = form .. " " .. module
    local list = out.modules[name.name] or {}
    out.modules[name.name] = list
    list[#list + 1] = module
  end
  Ast.walk(chunk, function(node: Ast.Node): boolean
    if node.kind == "Import" then
      bind(node.name, node.id, "type")
    elseif node.kind == "Local" and #node.bindings == #node.values then
      for i, name in ipairs(node.bindings) do
        local value = node.values[i]
        -- A name with a type written beside it is not the module's own type.
        if value ~= nil and value.kind == "Call" and node.types[i] == nil then
          bind(name, value.id, "value")
        end
      end
    end
    return true
  end)
  return out
end

--- Records what tokens `first` through `last` read, excluding indices in `skipped`. Adds to `inside` any name in
--- `names` (the parts of the source) and `*` if `own` (the returned record) is used as more than a prefix. Adds to
--- `outside` the members of bound modules, or `module *` if a module is used as more than a prefix.
local function read_tokens(tokens: Lexer.Tokens, first: integer, last: integer, skipped: {integer: boolean}, bound: Bound,
                           names: {string: boolean}, own: string, inside: Words, outside: Words)
  for i = first, last do
    if skipped[i] ~= true and Lexer.kind(tokens, i) == "identifier" then
      local name = Lexer.text(tokens, i)
      -- A name after a dot is a member name, never a local binding. A name before a dot is a prefix, and the member
      -- is read by name.
      local member = i > 1 and Lexer.kind(tokens, i - 1) == "."
      local after: string? = nil
      if Lexer.kind(tokens, i + 1) == "." and Lexer.kind(tokens, i + 2) == "identifier" then
        after = Lexer.text(tokens, i + 2)
      end
      if names[name] == true then inside.held[name] = true end
      if not member and bound.at[i] == nil then
        if name == own and after == nil then inside.held["*"] = true end
        for _, module in ipairs(bound.modules[name] or {}) do
          outside.held[module .. " " .. (after or "*")] = true
        end
      end
    end
  end
end

--- Adds to `uses` the function for each stage (`| module.path.f`) in templates written in calls of `chunk`: the build
--- writes a call to it there ([`lang.template_lower`]). Which functions take a template is not known here, so any
--- string literal with a slot that is the first argument of a call is treated as a template, if the source requires
--- the stage's module (a stage from another module is refused).
local function read_stages(chunk: Ast.Chunk, uses: Words)
  local required: mut {string: boolean} = {}
  for _, r in ipairs(chunk.requires) do
    required[r.module] = true
  end
  Ast.walk(chunk, function(node: Ast.Node): boolean
    local literal: Ast.Exp? = if node.kind == "Call" then node.args[1] else nil end
    if literal ~= nil and literal.kind == "String" and literal.value:find("{{", 1, true) ~= nil then
      for stage in literal.value:gmatch("|%s*([%a_][%w_.]*)") do
        local module, member = stage:match("^(.+)%.([^.]+)$")
        if module ~= nil and member ~= nil and required[module] == true then
          uses.held[module .. " " .. member] = true
        end
      end
    end
    return true
  end)
end

--- A part of a source: the tokens of a top-level declaration or statement, or of a member of the returned record.
local record Part
  names: {string}
  first: integer
  last: integer
  --- Whether another module reads what its tokens name: false for a statement no lowering takes a type from.
  names_read: boolean
  node?: Ast.Node
end

--- A place where a name is declared: a part, or a require that binds it, including in scopes inside the top level.
local record Site
  first: integer
  --- Either "part", or "bound" with what [`Bound`]'s `at` holds, prefixed by the enclosing scopes ([`paths_of`]). A
  --- use sees a name from its own scope or an enclosing scope, so two sites that change scopes change what a name
  --- means.
  kind: string
end

--- A scope inside the top level of a source.
local record Scope
  first: integer
  last: integer
  name: string
end

--- Returns the scopes of `chunk` inside its top level: each record, class, interface, function, and block, in source
--- order with enclosing scopes before the scopes they contain.
local function scopes_of(chunk: Ast.Chunk): {Scope}
  local out: mut {Scope} = {}
  Ast.walk(chunk, function(node: Ast.Node): boolean
    local called: string? = nil
    if node.kind == "Record" or node.kind == "Class" or node.kind == "Interface" then
      called = node.name.name
    elseif node.kind == "Fn" or (node.kind == "Block" and node ~= chunk.body) then
      called = node.kind
    end
    if called ~= nil then
      local base = Ast.base(node)
      out[#out + 1] = { first = base.first, last = base.last, name = called }
    end
    return true
  end)
  table.sort(out, function(a: Scope, b: Scope): boolean
    if a.first ~= b.first then return a.first < b.first end
    if a.last ~= b.last then return a.last > b.last end
    return a.name < b.name
  end)
  return out
end

--- Returns, for each token index in `places`, the names of the scopes in `scopes` that enclose it, outermost first,
--- or "" at the top level.
local function paths_of(scopes: {Scope}, places: mut {integer}): {integer: string}
  table.sort(places)
  local out: mut {integer: string} = {}
  -- The scopes that hold the token reached, and the path of each.
  local held: mut {{ last: integer, path: string }} = {}
  local at = 1
  local function leave(place: integer): string
    while #held > 0 and held[#held].last < place do
      table.remove(held)
    end
    return if #held > 0 then held[#held].path else "" end
  end
  for _, place in ipairs(places) do
    while true do
      local scope = scopes[at]
      if scope == nil or scope.first > place then break end
      local path = leave(scope.first) .. scope.name .. "/"
      held[#held + 1] = { last = scope.last, path = path }
      at = at + 1
    end
    out[place] = leave(place)
  end
  return out
end

--- Returns, for each name written in `part` that the source declares at `sites`, which sites come before `part`, lie
--- within it, and come after it. One name may be declared twice (a type in the record over one in the source, or an
--- overload), and which declaration a use means depends on their order, which the part's tokens do not show. The
--- tokens also do not show which module a name is bound to: a part that names two would read the same two if they
--- changed places.
local function order_of(tokens: Lexer.Tokens, part: Part, skipped: {integer: boolean}, sites: {string: {Site}}): string
  local out: Words = { held = {} }
  for i = part.first, part.last do
    if skipped[i] ~= true and Lexer.kind(tokens, i) == "identifier" then
      local name = Lexer.text(tokens, i)
      local list = sites[name]
      if list ~= nil then
        local text = name
        for _, one in ipairs(list) do
          text = text .. " " .. one.kind .. (if one.first < part.first then "<" elseif one.first > part.last then ">" else "=" end)
        end
        out.held[text] = true
      end
    end
  end
  return listed(out, "\n")
end

--- Returns the base name and the first member name that an assignment to `e` writes: `M`, `f` for `M.f.g`.
local function assigned(e: Ast.Exp): string, string
  local at = e
  local field = ""
  while at.kind == "Field" do
    field = at.name
    at = at.object
  end
  return if at.kind == "Name" then at.text else "" end, field
end

--- Returns the parts of `chunk` for a module that returns the top-level record `own`. The parts are the record's
--- members and every top-level statement except the record itself, requires that bind a name, and the `return`. Parts
--- with no name, and metamethods (which an operator reads, not a name), are in the first part.
local function parts_of(chunk: Ast.Chunk, own: Ast.Record, bound: Bound): {Part}
  local out: mut {Part} = {}
  local function add(names: {string}, node: Ast.Node, names_read: boolean)
    local base = Ast.base(node)
    out[#out + 1] = { names = names, first = base.first, last = base.last, names_read = names_read, node = node }
  end
  -- The head of the record: its kind, its type parameters, what it lists and its array part.
  local members = own.members
  local head_end = own.last
  if members[1] ~= nil then head_end = Ast.base(members[1]).first - 1 end
  out[1] = { names = {}, first = own.first, last = head_end, names_read = true }
  for _, m in ipairs(members) do
    local named = if m.kind == "Error" or m.kind == "Userdata" then "" else m.name.name end
    add(if named == "" or named:sub(1, 2) == "__" then {} else { named } end, m, true)
  end
  for _, s in ipairs(chunk.body.stats) do
    if s == own or s.kind == "Import" or s.kind == "Return" then
      -- The record is above; an import is read by the name it binds, and the `return` returns the record.
    elseif s.kind == "Local" then
      local names: mut {string} = {}
      for _, b in ipairs(s.bindings) do
        if bound.at[b.first] == nil then names[#names + 1] = b.name end
      end
      if #names > 0 then add(names, s, true) end
    elseif s.kind == "LocalFunction" or s.kind == "Record" or s.kind == "Interface" or s.kind == "Class" or
        s.kind == "Enum" or s.kind == "Alias" then
      add({ s.name.name }, s, true)
    elseif s.kind == "Function" then
      local head, member = s.path[1], s.path[2]
      local name = if head ~= nil then head.text else "" end
      if name == own.name.name and member ~= nil then name = member.text end
      add(if name:sub(1, 2) == "__" then {} else { name } end, s, true)
    elseif s.kind == "Assign" and #s.targets == 1 then
      -- Lowering reads only that the statement assigns the field ([`Declarations.Program.absent`]).
      local name, field = assigned(assert(s.targets[1]))
      if name == own.name.name then name = field end
      add(if name == "" or name:sub(1, 2) == "__" then {} else { name } end, s, false)
    else
      add({}, s, false)
    end
  end
  return out
end

--- Returns the record returned by `chunk` if `chunk` declares it at the top level and nothing else at the top level
--- has its name. Returns nil otherwise.
local function returned(chunk: Ast.Chunk): Ast.Record?
  local stats = chunk.body.stats
  local last = stats[#stats]
  if last == nil or last.kind ~= "Return" or #last.values ~= 1 then return nil end
  local value = assert(last.values[1])
  if value.kind ~= "Name" then return nil end
  local found: Ast.Record? = nil
  for _, s in ipairs(stats) do
    if s.kind == "Local" then
      for _, b in ipairs(s.bindings) do
        if b.name == value.text then return nil end
      end
    elseif s.kind == "LocalFunction" or s.kind == "Record" or s.kind == "Interface" or s.kind == "Class" or
        s.kind == "Enum" or s.kind == "Alias" or s.kind == "Import" then
      if s.name.name == value.text then
        if found ~= nil or s.kind ~= "Record" then return nil end
        found = s
      end
    end
  end
  return found
end

function ShapeKey.reads(chunk: Ast.Chunk): string
  local tokens = chunk.tokens
  local count = Lexer.count(tokens)
  for _, r in ipairs(chunk.requires) do
    if r.module == "" or r.module:find("[%s%c]") ~= nil then return "" end
  end
  local own = returned(chunk)
  local bound = bound_of(chunk)
  if own ~= nil then bound.at[own.name.first] = "" end
  local none: {integer: boolean} = {}
  local no_names: {string: boolean} = {}

  local uses: Words = { held = {} }
  read_stages(chunk, uses)
  read_tokens(tokens, 1, count, none, bound, no_names, "", { held = {} }, uses)
  for _, module in pairs(bound.unbound) do
    uses.held[module .. " *"] = true
  end
  local completed = false
  for i = 1, count do
    completed = completed or (Lexer.kind(tokens, i) == "identifier" and COMPLETED[Lexer.text(tokens, i)] == true)
  end
  if completed then
    for _, r in ipairs(chunk.requires) do
      uses.held[r.module .. " *"] = true
    end
  end
  local lines: mut {string} = { "u\t" .. listed(uses, "\t") }
  lines[#lines + 1] = if own ~= nil then "r" else "w" end
  local parts: {Part}
  if own ~= nil then
    parts = parts_of(chunk, own, bound)
  else
    parts = { { names = {}, first = 1, last = count, names_read = true, node = chunk } }
  end
  local names: mut {string: boolean} = {}
  -- Where each name is declared: the parts that have it and the requires that bind it.
  local sites: mut {string: mut {Site}} = {}
  local function site(name: string, first: integer, kind: string)
    local list = sites[name] or {}
    sites[name] = list
    list[#list + 1] = { first = first, kind = kind }
  end
  for _, part in ipairs(parts) do
    for _, name in ipairs(part.names) do
      names[name] = true
      site(name, part.first, "part")
    end
  end
  for i, module in pairs(bound.at) do
    site(Lexer.text(tokens, i), i, "bound " .. module)
  end
  -- A name declared once refers to that declaration everywhere. Only a name declared more than once needs its scope
  -- paths.
  local places: mut {integer} = {}
  for _, list in pairs(sites) do
    if #list > 1 then
      for _, one in ipairs(list) do
        places[#places + 1] = one.first
      end
    end
  end
  local paths: {integer: string} = if #places > 0 then paths_of(scopes_of(chunk), places) else {} end
  for name, list in pairs(sites) do
    if #list > 1 then
      local told: mut {Site} = {}
      for i, one in ipairs(list) do
        told[i] = { first = one.first, kind = (paths[one.first] or "") .. one.kind }
      end
      table.sort(told, function(a: Site, b: Site): boolean return a.first < b.first end)
      sites[name] = told
    end
  end
  local bodies = in_bodies(chunk)
  local own_name = if own ~= nil then own.name.name else "" end
  local function line_of(called: string, held: {Part}): string
    local texts: mut {string} = {}
    local inside: Words = { held = {} }
    local outside: Words = { held = {} }
    for _, part in ipairs(held) do
      local ended = if part.first > 1 then Lexer.yend(tokens, part.first - 1) else 0 end
      for i = part.first, part.last do
        if bodies[i] ~= true then texts[#texts + 1] = spelled(tokens, i, ended) end
        ended = Lexer.yend(tokens, i)
      end
      if part.names_read then
        read_tokens(tokens, part.first, part.last, bodies, bound, names, own_name, inside, outside)
        texts[#texts + 1] = order_of(tokens, part, bodies, sites)
        local node = part.node
        if node ~= nil then
          Ast.walk(node, function(n: Ast.Node): boolean
            local id = Ast.base(n).id
            local module = bound.unbound[id]
            if module ~= nil then outside.held[module .. " *"] = true end
            -- A module bound to a member of the record is that member for whoever reads it.
            if n.kind == "Import" then outside.held[n.module .. " *"] = true end
            return n.kind ~= "Block" or n == chunk.body
          end)
        end
      end
    end
    return table.concat({ "p", called, Digests.hex_sha256(table.concat(texts, "\n")), listed(inside, " "),
      listed(outside, "\t") }, "\t")
  end
  local unnamed: mut {Part} = {}
  local named: mut {string} = {}
  for _, part in ipairs(parts) do
    if #part.names == 0 then
      unnamed[#unnamed + 1] = part
    else
      named[#named + 1] = line_of(table.concat(part.names, " "), { part })
    end
  end
  lines[#lines + 1] = line_of("", unnamed)
  for _, line in ipairs(named) do
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

function ShapeKey.reads_of(text: string, name: string): string
  local parsed = Parser.parse(Lexer.lex(text, name), name, "tl")
  return if #parsed.errors == 0 then ShapeKey.reads(parsed.chunk) else "" end
end

return ShapeKey
