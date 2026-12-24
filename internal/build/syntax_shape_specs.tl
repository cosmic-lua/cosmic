--- Resolves `Shape.record_of("Module.Record")` where a module is compiled: the call names a record, and this reads the
--- record's declaration off the checker's types and splices into the call a Teal function that builds the record field by
--- field from the [`cosmic.shape`] checks of its fields' types, and a node that describes the fields. The checker types
--- that code as any other, so the call's result is typed as the record by what builds it.
---
--- The build is where this runs, not the program: a record's declaration is source, and reading it is the compiler's
--- work, which a program built into an executable does not carry. A call is rewritten in the compile's input alone; the
--- source a module is stored and shown under is what its author wrote.
---
--- The name is one of
---
--- - `Record` or `Record.Inner`, a record declared above the call in a block the call is in, however the module ends
---   (a test or an example declares its own and returns no type), or
--- - `module.name.Record`, a record the module `module.name` declares inside the record it returns, which the calling
---   module must `require` at its top level (`local Fs = require("cosmic.fs")`), so the compile is keyed by the whole
---   of it ([`internal.build.shape_key`]).
---
--- What a record may hold is what [`cosmic.shape`] can check: strings, integers, numbers, booleans and `any`; arrays and
--- string-keyed maps of those; enums, as `one_of` in byte order; records of those; a union of records each told by a
--- field it alone declares ([`Declarations.presence_field`]), as the one whose field the value holds; and `T?` for a
--- field that may be missing. Anything else (a function, another union of more than one type, a generic, an interface,
--- a class, a record that holds itself) is refused where the call is, naming the field.
local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local Lexer = require("lang.lexer")
local Driver = require("internal.build.driver")
local Match = require("internal.build.syntax_match")
local Node = require("internal.build.syntax_node")
local RecordCalls = require("internal.build.syntax_record_calls")
local Relation = require("lang.relation")
local Types = require("lang.types")

local record ShapeSpecs
  --- One call's resolution.
  type Splice = RecordCalls.Splice

  --- What [`ShapeSpecs.splices`] found of a source.
  type Found = RecordCalls.Found

  --- What a compile splices into `source`, the text `module` of `build` was read from: for each
  --- `Shape.record_of("name")` it holds, the call's spec and the node that describes the record, put after the name
  --- on its own line, so the lines a message names do not move, but columns after the call on that line do. Each is a
  --- [`ShapeSpecs.Splice`], the last in the source first. None for a source that has no such call, which is every
  --- module but the few that use it, or that the compiler would refuse anyway.
  ---
  --- Where a call cannot be resolved (a name that is not a string literal, a record the module does not reach, a
  --- field with no shape), none, and the refusal ([`ShapeSpecs.Found`]). A text that does not parse has none. With
  --- `recovered`, the calls in what the parser recovers of it are read, a call that cannot be resolved is left out, and
  --- nothing is refused.
  splices: function(build: Driver.Build, module: string, file: string, source: string, recovered?: boolean): Found

  --- `source` with each of `splices` put in, the last first as [`ShapeSpecs.splices`] returns them.
  spliced: function(source: string, splices: {Splice}): string
end

local type Type = Types.Type

--- Names in byte order.
local function sorted(names: {string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

local LEAVES <const>: {string: boolean} = {
  string = true, integer = true, number = true, boolean = true, any = true,
}

--- What the generator reads and keeps while it writes one record's code.
local record Gen
  --- The name the calling module gives cosmic.shape.
  shape: string
  store: Types.Store
  --- What tells which interfaces a declaration lists, for the fields it has from them.
  judge: Relation.Judge
  --- Where the call stands, for how the module spells a type.
  names: RecordCalls.Namer
  --- The records being read, which none may hold.
  holding: mut {Types.Decl: boolean}
  --- A number for each local the code names, so that no name is declared twice in it.
  mut count: integer
  --- The local that holds the [`Shape.Mode`] of the record being written: whether it refuses a key it does not name, or
  --- passes over a value that does not fit where it can.
  mut mode: string
  --- The doc comments of the fields of the records the calling module declares, by the record and the field's name.
  docs: {Types.Decl: {string: string}}
end

--- What the comments `doc` say, on one line and with no link's brackets, or nil for none.
local function said(doc: {Lexer.Comment}?): string?
  local words: mut {string} = {}
  for _, comment in ipairs(doc or {}) do
    local text = comment.text:match("^%-%-%-%s*(.-)%s*$")
    if text ~= nil and text ~= "" then words[#words + 1] = text end
  end
  if #words == 0 then return nil end
  return (table.concat(words, " "):gsub("%[(`[^`]*`)%]", "%1"))
end

--- The doc comments of the fields of each record `outcome` declares. A record of another module has none here: a compile is
--- kept under the tokens of the modules it requires, not their comments, so it would go stale.
local function docs_of(outcome: Driver.Outcome): {Types.Decl: {string: string}}
  local out: mut {Types.Decl: {string: string}} = {}
  local lowered = outcome.lowered
  if lowered == nil then return out end
  Node.walk(outcome.chunk, function(node: Ast.Node)
    if node.kind ~= "Record" then return end
    local entry = lowered.entries[node.name.id]
    local decl = if entry ~= nil then entry.decl else nil end
    if decl == nil then return end
    local fields: mut {string: string} = {}
    for _, member in ipairs(node.members) do
      if member.kind == "FieldDecl" then
        local text = said(member.doc)
        if text ~= nil then fields[member.name.name] = text end
      end
    end
    out[decl] = fields
  end)
  return out
end

--- The next number for a local.
local function fresh(g: Gen): integer
  g.count = g.count + 1
  return g.count
end

--- What the generator writes for a type: the Teal expression that is its spec, and the one that is its node.
local record Written
  spec: string
  node: string
end

--- The check of a union of records, which names [`gen_spec`] and which it names.
local record Unions
end

local gen_spec: function(g: Gen, t: Type, path: string): Written?, string

--- A node's text with `optional` set: the first `optional = false` in it is its own.
local function optional_node(node: string): string
  return (node:gsub("optional = false", "optional = true", 1))
end

--- The most fields a record may have: its check names two locals for each field, and a Lua function holds 200.
local MOST_FIELDS <const> = 90

--- The check of the record `decl` at `path`, as a function of its [`Shape.Mode`] (whether it refuses a key it does not
--- name, or passes over a value that does not fit), over the checks
--- of its fields, and the node that describes its fields. Where the record has a field of a type the generator cannot
--- spell, nil and why.
local function gen_record(g: Gen, t_of_decl: Type, decl: Types.Decl, path: string): Written?, string -- checked: not_assigned
  local body = decl.body
  if body == nil then return nil, path .. ": a declaration the checker did not resolve" end
  if body.array ~= nil then return nil, path .. ": a record that is also an array has no shape" end
  -- A record has the fields it declares and the ones it has from the interfaces it lists and leaves out.
  local fields: mut {Types.Field} = {}
  for _, field in ipairs(body.fields) do
    fields[#fields + 1] = field
  end
  for _, field in ipairs(Declarations.inherited(g.store, g.judge, decl)) do
    fields[#fields + 1] = field
  end
  if g.holding[decl] == true then
    return nil, path .. ": a record that holds itself has no finite shape"
  end
  if #fields > MOST_FIELDS then
    return nil, ("%s: a record with more fields than the %d allowed has no check: the function that checks it would name more " ..
      "locals than Lua allows; split the record"):format(path, MOST_FIELDS)
  end
  local spelled = RecordCalls.spelling(g.names, t_of_decl, decl)
  if spelled == nil then
    return nil, path .. ": the module cannot name this record, which is declared where it does not reach: declare it " ..
      "in the calling module or in a module it requires at its top level"
  end
  g.holding[decl] = true
  table.sort(fields, function(x: Types.Field, y: Types.Field): boolean return x.name < y.name end)
  local S = g.shape
  local own = "sh_s" .. tostring(fresh(g))
  local outer = g.mode
  g.mode = own
  local checks: mut {string} = {}
  local reads: mut {string} = {}
  local names: mut {string} = {}
  local built: mut {string} = {}
  local nodes: mut {string} = {}
  for _, field in ipairs(fields) do
    local k = fresh(g)
    local written, why = gen_spec(g, field.type, path .. "." .. field.name)
    if written == nil then
      g.holding[decl] = nil
      g.mode = outer
      return nil, why
    end
    -- A field written `f?: T` is omittable whatever `T` is, and a field of `any` may be nil, as `any` holds nil: the store
    -- folds `any?` into `any`, so the union that would say so is gone from the field's type.
    local nilable = field.omittable == true or field.type == g.store.any
    local inner, node = written.spec, written.node
    if nilable and not ((field.type.tag == "union") and field.type.nilable) then
      inner = S .. ".build.optional(" .. own .. ", " .. inner .. ")"
      node = optional_node(node)
    end
    local about = (g.docs[decl] or {})[field.name]
    if about ~= nil then node = ("{ about = %q, "):format(about) .. node:sub(3) end
    checks[#checks + 1] = ("local sh_c%d = %s "):format(k, inner)
    reads[#reads + 1] = ("local sh_f%d, sh_v%d = sh_c%d.check(sh_get(sh_t, %q)) " ..
      "if not sh_f%d then return false, %s.build.under(sh_v%d, %q) end"):format(
        k, k, k, field.name, k, S, k, field.name)
    names[#names + 1] = ("%q"):format(field.name)
    built[#built + 1] = ("[%q] = sh_v%d"):format(field.name, k)
    nodes[#nodes + 1] = ("[%q] = %s"):format(field.name, node)
  end
  g.holding[decl] = nil
  g.mode = outer
  local get = if #names > 0 then "local sh_get = " .. S .. ".build.get " else "" end
  local check = ("(function(%s: %s.Mode): %s.Spec<%s> %slocal sh_n: {string} = { %s } " ..
    "%sreturn { check = function(sh_value: any): (true, %s) | (false, %s.Miss) " ..
    "local sh_f, sh_t = %s.build.object(sh_value, sh_n, %s) if not sh_f then return false, sh_t end %s " ..
    "local sh_r: %s = { %s } return true, sh_r end } end)"):format(own, S, S, spelled, table.concat(checks),
      table.concat(names, ", "), get, spelled, S, S, own, table.concat(reads, " "), spelled, table.concat(built, ", "))
  return { spec = check, node = ('{ kind = "record", optional = false, fields = { %s } }'):format(table.concat(nodes, ", ")) }, ""
end

--- The Teal expression, over the `shape` alias, that is the spec of `t`, and the node that describes it, or nil and why
--- `t` has none. `path` names where `t` is, for the message. The local that holds the record's [`Shape.Mode`] is
--- `g.mode`.
gen_spec = function(g: Gen, t: Type, path: string): Written?, string
  local S = g.shape
  if t.atom == true then
    if LEAVES[t.tag] == true then
      return { spec = S .. "." .. tostring(t.tag), node = ('{ kind = "%s", optional = false }'):format(tostring(t.tag)) }, ""
    end
    if t.tag == "invalid" then return nil, path .. ": a type the checker did not resolve" end
    return nil, ("%s: a %s type has no shape"):format(path, t.tag)
  elseif t.tag == "array" then
    local inner, why = gen_spec(g, t.element, path .. "[]")
    if inner == nil then return nil, why end
    return { spec = S .. ".build.list(" .. g.mode .. ", " .. inner.spec .. ")",
      node = ('{ kind = "list", optional = false, of = %s }'):format(inner.node) }, ""
  elseif t.tag == "map" then
    local key = t.key
    if not ((key.atom == true) and key.tag == "string") then
      return nil, path .. ": a map keyed by anything but a string has no shape"
    end
    local inner, why = gen_spec(g, t.value, path .. "{}")
    if inner == nil then return nil, why end
    return { spec = S .. ".build.map(" .. g.mode .. ", " .. inner.spec .. ")",
      node = ('{ kind = "map", optional = false, of = %s }'):format(inner.node) }, ""
  elseif t.tag == "union" then
    if #t.members > 1 then
      local written, why = Unions.gen(g, t, path)
      if written == nil then return nil, why end
      if t.nilable then
        return { spec = S .. ".build.optional(" .. g.mode .. ", " .. written.spec .. ")", node = optional_node(written.node) }, ""
      end
      return written, ""
    end
    local inner, why = gen_spec(g, assert(t.members[1]), path)
    if inner == nil then return nil, why end
    return { spec = S .. ".build.optional(" .. g.mode .. ", " .. inner.spec .. ")", node = optional_node(inner.node) }, ""
  elseif t.tag == "named" then
    local decl = t.decl
    local body = decl.body
    if #t.args > 0 or (body ~= nil and #body.tparams > 0) then
      return nil, path .. ": a generic type has no shape"
    end
    if decl.kind == "enum" then
      local values: {string} = if body ~= nil then sorted(body.values) else {} end
      if #values == 0 then return nil, path .. ": an enum with no values has no shape" end
      local spelled = RecordCalls.spelling(g.names, t, decl)
      if spelled == nil then
        return nil, path .. ": the module cannot name this enum, which is declared where it does not reach: declare " ..
          "it in the calling module or in a module it requires at its top level"
      end
      local arms: mut {string} = {}
      local listed: mut {string} = {}
      for _, value in ipairs(values) do
        arms[#arms + 1] = ('if sh_v == %q then return true, %q end'):format(value, value)
        listed[#listed + 1] = ("%q"):format(value)
      end
      return { spec = ("(function(): %s.Spec<%s> return { check = function(sh_v: any): (true, %s) | (false, %s.Miss) %s " ..
        "return false, %s.build.not_one_of(sh_v, %s) end } end)()"):format(S, spelled, spelled, S, table.concat(arms, " "),
          S, table.concat(listed, ", ")),
        node = ('{ kind = "one_of", optional = false, values = { %s } }'):format(table.concat(listed, ", ")) }, ""
    elseif decl.kind == "record" then
      local written, why = gen_record(g, t, decl, path)
      if written == nil then return nil, why end
      return { spec = written.spec .. "(" .. g.mode .. ")", node = written.node }, ""
    elseif decl.kind == "userdata" then
      return nil, path .. ": a userdata record has no shape"
    elseif decl.kind == "alias" then
      return nil, path .. ": a recursive alias has no shape"
    elseif decl.kind == "integer_enum" then
      -- TODO: give an integer enum a shape that checks its members, once a program of the tree validates one.
      return nil, path .. ": an integer enum has no shape yet"
    end
    return nil, ("%s: %s has no shape"):format(path, if decl.kind == "interface" then "an interface" else "a class" end)
  elseif t.tag == "fn" then
    return nil, path .. ": a function has no shape"
  end
  return nil, path .. ": a generic type has no shape"
end

local type Splice = ShapeSpecs.Splice

--- The comment that leaves a use of `record_of` unresolved on purpose, on the line of the use, wherever it is.
local UNRESOLVED_ON_PURPOSE <const> = "-- record_of: unresolved on purpose"

--- The check of the union `t` of records at `path`, each told by a field it alone declares
--- ([`Declarations.presence_field`]): the value is the record whose field it holds, and one that holds none or two is refused. Nil and why for a union of
--- anything else, or of records no field tells apart.
function Unions.gen(g: Gen, t: Types.Union, path: string): Written?, string
  local records: mut {Types.Named} = {}
  local refused = path .. ": a union of more than one type has no shape unless each member is a record that " ..
    "requires a field no other declares; `T?` is the one other it has, and an enum a choice"
  for _, m in ipairs(t.members) do
    if not ((m.tag == "named")) or m.decl.kind ~= "record" or m.value or #m.args > 0 then
      return nil, refused
    end
    records[#records + 1] = m
  end
  local spelled: mut {string} = {}
  local by: mut {string} = {}
  for i, r in ipairs(records) do
    local field = Declarations.presence_field(g.store, g.judge, records, r)
    local named = RecordCalls.spelling(g.names, r, r.decl)
    if field == nil then
      return nil, refused .. " (" .. Types.decl_name(r.decl) .. " has none)"
    elseif named == nil then
      return nil, path .. ": the module cannot name this record, which is declared where it does not reach: declare " ..
        "it in the calling module or in a module it requires at its top level"
    end
    by[i] = field
    spelled[i] = named
  end
  local S = g.shape
  local whole = table.concat(spelled, " | ")
  local checks: mut {string} = {}
  local arms: mut {string} = {}
  local nodes: mut {string} = {}
  local names: mut {string} = {}
  for i, r in ipairs(records) do
    local k = fresh(g)
    local written, why = gen_spec(g, r, path)
    if written == nil then return nil, why end
    checks[#checks + 1] = ("local sh_c%d = %s "):format(k, written.spec)
    -- The last arm needs no test: `arm` names one of them.
    local told = if i < #records then ("if sh_i == %d then return sh_c%d.check(sh_v) end "):format(i, k) else ("return sh_c%d.check(sh_v) "):format(k) end
    arms[#arms + 1] = told
    nodes[#nodes + 1] = written.node
    names[#names + 1] = ("%q"):format(by[i])
  end
  local spec = ("(function(): %s.Spec<%s> %sreturn { check = function(sh_v: any): (true, %s) | (false, %s.Miss) " ..
    "local sh_f, sh_i = %s.build.arm(sh_v, { %s }) if not sh_f then return false, sh_i end %send } end)()"):format(S, whole,
      table.concat(checks), whole, S, S, table.concat(names, ", "), table.concat(arms))
  return { spec = spec, node = ('{ kind = "union", optional = false, arms = { %s }, by = { %s } }'):format(
    table.concat(nodes, ", "), table.concat(names, ", ")) }, ""
end

--- What to write for a name the build cannot read, and for one that is no record.
local QUOTED <const> = "write the name out in the call: `%s.record_of(\"Name\")`"
local NAMED <const> = "name a record this module declares above the call, or one of a module it requires at its top level"

--- The first use of cosmic.shape's `record_of` that the build does not complete, as a refusal, or nil
--- ([`RecordCalls.stray_use`] says what is followed). A call that way raises when it runs; the build refuses it where it
--- stands, unless the first line of the use ends in the comment [`UNRESOLVED_ON_PURPOSE`].
local function stray_use(read: Driver.Outcome, source: string, shape: string?): ShapeSpecs.Found?
  local stray = RecordCalls.stray_use(read.chunk, source, "cosmic.shape", shape, { record_of = true }, UNRESOLVED_ON_PURPOSE)
  if stray == nil then
    return nil
  end
  return RecordCalls.refused(read, stray.node, "record_of: read other than as a call written Shape.record_of(\"Name\"), which " ..
      "the build completes; written so, it has no check and raises when it runs",
    "bind cosmic.shape at the module's top level and call Shape.record_of(\"Name\") there; a use that means to fail at run " ..
      "time ends its first line in `" .. UNRESOLVED_ON_PURPOSE .. "`")
end

function ShapeSpecs.splices(build: Driver.Build, module: string, file: string, source: string,
                            recovered?: boolean): ShapeSpecs.Found
  if not source:find("record_of", 1, true) then
    return { splices = {} }
  end
  -- A module that names `record_of` without requiring cosmic.shape at its top level (in a comment, a string, or
  -- another table's field) has nothing to splice: that is seen in its syntax, before lowering it and all it requires.
  -- The use of `record_of` that the build does not complete is a matter of syntax too, so it is refused here, before the
  -- early return: a module that reads it through `require("cosmic.shape")` inline requires nothing at its top level.
  -- The examples of a guide are functions (internal/build/doctest/generate.tl), and a `Shape` they require is not one the splicer
  -- finds, so their `record_of` calls get no check from the build and raise if an example runs: a guide is not refused.
  local read = build:parsed(module)
  if read ~= nil and not read.broken then
    local top = RecordCalls.required(read.chunk)["cosmic.shape"]
    if file:sub(-3) ~= ".md" and recovered ~= true then
      local stray = stray_use(read, source, top)
      if stray ~= nil then return stray end
    end
    if top == nil then
      return { splices = {} }
    end
  end
  build:lower({ module })
  local outcome = build:result(module, false)
  if outcome == nil or (outcome.broken and recovered ~= true) then
    return { splices = {} }
  end
  local chunk = outcome.chunk
  local aliases = RecordCalls.required(chunk)
  local shape = aliases["cosmic.shape"]
  if shape == nil then
    return { splices = {} }
  end
  local pattern = assert(Match.compile("$S.record_of($N, $$$MORE)"))
  local calls: mut {Match.Hit} = {}
  for _, hit in ipairs(Match.find_all(pattern, chunk, chunk)) do
    local on = hit.caps["_S"]
    local head = if on ~= nil then on.nodes[1] else nil end
    if head ~= nil and (head.kind == "Name") and head.text == shape then
      calls[#calls + 1] = hit
    end
  end
  local docs: {Types.Decl: {string: string}} = if #calls > 0 then docs_of(outcome) else {} end
  local splices: mut {Splice} = {}
  --- The splice of the call `hit`, none for one that needs none, or its refusal.
  local function resolved(hit: Match.Hit): ShapeSpecs.Found
    local where = shape .. ".record_of"
    --- The refusal of this call for `why`.
    local function refused(why: string, fix: string): ShapeSpecs.Found
      return RecordCalls.refused(outcome, hit.node, where .. why, fix)
    end
    local more = hit.caps["___MORE"]
    -- A call that already has its check and node is left as it is: they are functions and data the checker types.
    if more ~= nil and #more.nodes > 0 then return { splices = {} } end
    local named = assert(hit.caps["_N"], "the pattern captures _N")
    local literal = named.nodes[1]
    if literal == nil or not ((literal.kind == "String")) then
      return refused(": the name must be a string literal, which the build reads", QUOTED:format(shape))
    end
    local name_token = named.first
    local written = Lexer.text(chunk.tokens, name_token)
    local quote = written:sub(1, 1)
    if literal.long or (quote ~= '"' and quote ~= "'") or written:find("\\", 1, true) ~= nil then
      return refused(": the name must be a plain quoted string with no escape in it", QUOTED:format(shape))
    end
    local target, unresolved = RecordCalls.resolve_name(build, outcome, literal.value, Node.base(hit.node).first, aliases)
    if target == nil then
      return refused(("(%q): %s"):format(literal.value, unresolved), NAMED)
    end
    local at = target.type
    if not ((at.tag == "named")) or at.decl.kind ~= "record" then
      local what = "a type, not a record"
      if (at.tag == "named") then
        what = if at.decl.kind == "enum" then "an enum, not a record" else
          "a " .. at.decl.kind .. ", not a record" end
      end
      return refused(("(%q): it is %s"):format(literal.value, what),
        if at.tag == "named" and at.decl.kind == "enum" then "call " .. shape .. ".one_of with its values" else NAMED end)
    end
    local g: Gen = {
      shape = shape, store = build.program.store, judge = build.program.judge, holding = {}, count = 0, mode = "",
      docs = docs,
      names = {
        program = build.program, module = module, aliases = aliases, target = at.decl, spelled = target.spelled,
        visible = RecordCalls.visible(outcome, Node.base(hit.node).first),
      },
    }
    local made, refusal = gen_record(g, at, at.decl, literal.value)
    if made == nil then
      return refused(("(%q): %s"):format(literal.value, refusal),
        "make the record one that has a shape, or check the value by a spec written by hand")
    end
    return { splices = { {
      at = Lexer.stop(chunk.tokens, name_token) - 1,
      text = ", " .. made.spec .. ", " .. made.node,
    } } }
  end
  for _, hit in ipairs(calls) do
    local found = resolved(hit)
    if found.refusal ~= nil and recovered ~= true then return found end
    for _, splice in ipairs(found.splices) do
      splices[#splices + 1] = splice
    end
  end
  table.sort(splices, function(a: Splice, b: Splice): boolean
    return a.at > b.at
  end)
  return { splices = splices }
end

function ShapeSpecs.spliced(source: string, splices: {Splice}): string
  return RecordCalls.spliced(source, splices)
end

return ShapeSpecs
