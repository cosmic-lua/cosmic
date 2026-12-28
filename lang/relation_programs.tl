--- Test fixture for [`lang.relation`]. Includes the declarations from [`lang.types_programs`] plus declarations that
--- the relation reads:
---
--- - interfaces and the records, classes and generics that list them
--- - a record with an array part that takes a type parameter
--- - records that differ in whether a function never returns
local Programs = require("lang.types_programs")
local Relation = require("lang.relation")
local Types = require("lang.types")

local record RelationPrograms
  type Fixture = Programs.Fixture

  --- Returns [`Programs.fixture`] with these additions in module `m`:
  ---
  --- - `Event` (interface), and `KeyEvent` and `MouseEvent` (records that list `Event`)
  --- - `Source<T>` (interface), `IntSource` (class that lists `Source<integer>`), `Box<T>` (lists `Source<T>`, with a
  ---   `mut` field), `Wrapped<T>` (lists `Source<{T}>`), and `Gen<T>` (lists `Source<function<U>(U, T): U>`, whose
  ---   argument holds `T` inside a binder)
  --- - `ReadWriter` (interface that extends [`Stream.Reader`]) and `Duplex` (class that lists `ReadWriter`)
  --- - `Ordered` (interface) and `Ranked` (class that lists `Ordered`)
  --- - `Ring<T>` (record whose array part is `T`)
  --- - `Quiet` (record whose `die` never returns) and `Loud` (record whose `die` may return)
  ---
  --- The names without type parameters are added to `plain`, so [`Programs.generate`] draws them.
  fixture: function(store: Types.Store): Fixture

  --- A store, the fixture's declarations in it and a judge of it.
  record World
    store: Types.Store
    fixture: Fixture
    judge: Relation.Judge
  end

  world: function(): World

  --- Returns the use of the fixture's declaration `name` with `args`.
  named: function(w: World, name: string, args?: {Types.Type}): Types.Type

  --- Returns the type `function(params): returns` with one alternative.
  func: function(w: World, params: {Types.Type}, returns: {Types.Type}): Types.Type

  --- Returns the type `function(params)`, which returns nothing.
  nothing: function(w: World, params: {Types.Type}): Types.Type

  --- Returns the kinds and positions of the steps in `r`, such as `parameter 1 > element`.
  steps: function(r: Relation.Refusal): string

  --- Returns `t` formatted as an error prints it.
  shown: function(t: Types.Type): string

  --- Returns true if `a` is below `b`. Fails if the result and the reason disagree.
  below: function(w: World, a: Types.Type, b: Types.Type): boolean

  --- Returns the reason `a` is not below `b`. Fails if `a` is below `b`.
  refusal: function(w: World, a: Types.Type, b: Types.Type): Relation.Refusal

  --- Fails unless `a` is not below `b` for the rule `code` at `path` (as [`RelationPrograms.steps`] writes it, or ""
  --- for no path). Returns the reason.
  refused: function(w: World, a: Types.Type, b: Types.Type, code: Relation.Code, path?: string): Relation.Refusal

  --- Returns the code of `r`, or "" if `r` is nil.
  code_of: function(r: Relation.Refusal?): string
end

--- Returns a body with `fields`, the types in `supers`, and the type parameters in `tparams`.
local function body(fields: mut {Types.Field}, supers?: mut {Types.Type}, tparams?: mut {Types.DeclParam}): Types.Body
  return { tparams = tparams or {}, supers = supers or {}, fields = fields, methods = {}, values = {} }
end

function RelationPrograms.fixture(store: Types.Store): Programs.Fixture
  local fixture = Programs.fixture(store)
  local d = fixture.decls
  local function declare(kind: Types.DeclKind, name: string, arity: integer, plain: boolean): Types.Decl
    local decl = store:declare(kind, "m", { name }, arity)
    d[name] = decl
    if plain then
      fixture.plain[#fixture.plain + 1] = name
    end
    return decl
  end
  local function use(name: string, args?: {Types.Type}): Types.Type
    local decl = d[name]
    assert(decl, "`use` names a declaration that `fixture` made")
    return store:named(decl, args)
  end
  local event = declare("interface", "Event", 0, true)
  local key = declare("record", "KeyEvent", 0, true)
  local mouse = declare("record", "MouseEvent", 0, true)
  local source = declare("interface", "Source", 1, false)
  local int_source = declare("class", "IntSource", 0, true)
  local box = declare("class", "Box", 1, false)
  local wrapped = declare("class", "Wrapped", 1, false)
  local gen = declare("class", "Gen", 1, false)
  local read_write = declare("interface", "ReadWriter", 0, true)
  local duplex = declare("class", "Duplex", 0, true)
  local ordered = declare("interface", "Ordered", 0, true)
  local ranked = declare("class", "Ranked", 0, true)
  local ring = declare("record", "Ring", 1, false)
  local quiet = declare("record", "Quiet", 0, true)
  local loud = declare("record", "Loud", 0, true)

  store:define(event, body({ { name = "name", type = store.string } }))
  store:define(key, body({ { name = "name", type = store.string }, { name = "key", type = store.string } }, { use("Event") }))
  store:define(mouse, body({ { name = "name", type = store.string }, { name = "x", type = store.integer } }, { use("Event") }))

  store:define(source, body({ { name = "last", type = store:var(0, 0) } }, nil, { { name = "T" } }))
  store:define(int_source, body({ { name = "last", type = store.integer } }, { use("Source", { store.integer }) }))
  -- A `mut` field makes Box invariant in `T`, whereas Source is covariant.
  store:define(box, body({ { name = "last", type = store:var(0, 0), mut = true } }, { use("Source", { store:var(0, 0) }) }, { { name = "T" } }))
  store:define(wrapped, body({ { name = "last", type = store:array(store:var(0, 0)) } }, { use("Source", { store:array(store:var(0, 0)) }) }, { { name = "T" } }))
  -- function<U>(U, T): U, where T is the variable of Gen and U the function's own.
  local generic = store:fn({
    tparams = { {} },
    params = { { type = store:var(0, 0) }, { type = store:var(1, 0) } },
    rets = { { items = { store:var(0, 0) } } },
  })
  store:define(gen, body({ { name = "last", type = generic } }, { use("Source", { generic }) }, { { name = "T" } }))

  local reader = d["Stream.Reader"]
  assert(reader, "`Programs.fixture` declares `Stream.Reader`")
  local reader_body = reader.body
  assert(reader_body ~= nil)
  local read_field = reader_body.fields[1]
  assert(read_field, "`Stream.Reader` has its `read` field")
  local read = read_field.type
  store:define(read_write, body({ { name = "read", type = read } }, { use("Stream.Reader") }))
  store:define(duplex, body({ { name = "read", type = read } }, { use("ReadWriter") }))

  store:define(ordered, body({ { name = "rank", type = store.integer } }))
  store:define(ranked, body({ { name = "rank", type = store.integer } }, { use("Ordered") }))

  local ring_body = body({}, nil, { { name = "T" } })
  ring_body.array = store:var(0, 0)
  store:define(ring, ring_body)

  store:define(quiet, body({ { name = "die", type = store:fn({ rets = {} }) } }))
  store:define(loud, body({ { name = "die", type = store:fn({}) } }))
  return fixture
end

function RelationPrograms.world(): RelationPrograms.World
  local store = Types.new()
  local fixture = RelationPrograms.fixture(store)
  return { store = store, fixture = fixture, judge = Relation.new(store) }
end

function RelationPrograms.named(w: RelationPrograms.World, name: string, args?: {Types.Type}): Types.Type
  local decl = w.fixture.decls[name]
  assert(decl, "`RelationPrograms.named` is given a name of the fixture")
  return w.store:named(decl, args)
end

function RelationPrograms.func(w: RelationPrograms.World, params: {Types.Type}, returns: {Types.Type}): Types.Type
  local list: mut {Types.Param} = {}
  for i, p in ipairs(params) do
    list[i] = { type = p }
  end
  return w.store:fn({ params = list, rets = { { items = returns } } })
end

function RelationPrograms.nothing(w: RelationPrograms.World, params: {Types.Type}): Types.Type
  local list: mut {Types.Param} = {}
  for i, p in ipairs(params) do
    list[i] = { type = p }
  end
  return w.store:fn({ params = list })
end

function RelationPrograms.steps(r: Relation.Refusal): string
  local out: mut {string} = {}
  for _, step in ipairs(r.path) do
    local index = step.index
    out[#out + 1] = if index ~= nil then step.kind .. " " .. tostring(index) else step.kind end
  end
  return table.concat(out, " > ")
end

function RelationPrograms.shown(t: Types.Type): string
  return Types.display(t)
end

function RelationPrograms.below(w: RelationPrograms.World, a: Types.Type, b: Types.Type): boolean
  local fast = w.judge:subtype(a, b)
  local reason = w.judge:refuse(a, b)
  assert(fast == (reason == nil), Types.display(a) .. " against " .. Types.display(b) ..
      ": the answer and the reason disagree")
  return fast
end

function RelationPrograms.refusal(w: RelationPrograms.World, a: Types.Type, b: Types.Type): Relation.Refusal
  local reason = w.judge:refuse(a, b)
  assert(reason ~= nil, Types.display(a) .. " is below " .. Types.display(b))
  assert(not w.judge:subtype(a, b), Types.display(a) .. " is below " .. Types.display(b))
  return reason
end

function RelationPrograms.refused(
    w: RelationPrograms.World, a: Types.Type, b: Types.Type, code: Relation.Code, path?: string
): Relation.Refusal
  local r = RelationPrograms.refusal(w, a, b)
  assert(r.code == code and RelationPrograms.steps(r) == (path or ""),
    Types.display(a) .. " against " .. Types.display(b) .. ": " .. Relation.trace(r) .. ", not " .. code ..
      " at " .. (path or "here"))
  return r
end

function RelationPrograms.code_of(r: Relation.Refusal?): string
  if r == nil then
    return ""
  end
  return r.code
end

return RelationPrograms
