--- What the checker makes of an assignment: the place each target is, and what the place takes.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local LoadOrder = require("lang.load_order")
local Types = require("lang.types")
local type Type = Types.Type
local type Decl = Types.Decl
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local base_of = Context.base_of
local below = Context.below
local id_key = Context.id_key
local nilable = Context.nilable
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local tq = Context.tq
local untrusted = Context.untrusted
local Refusals = require("lang.check.refusals")
local Names = require("lang.check.names")
local Lookup = require("lang.check.members")
local ValueLists = require("lang.check.values")
local TableLiterals = require("lang.check.table_literals")
local Unfilled = require("lang.check.unfilled")
local Fields = require("lang.check.fields")
local Places = require("lang.check.places")
local Writes = require("lang.check.writes")
local Tests = require("lang.check.tests")
local Operands = require("lang.check.operands")
local PLACE_KINDS = Places.PLACE_KINDS
local type Pending = Writes.Pending
local type Values = ValueLists.Values
local expect = Refusals.expect
local field_unknown = Fields.field_unknown
local key_names = Fields.key_names
local key_ok = Fields.key_ok
local member_read = Fields.member_read
local member_types = Fields.member_types
local members_index = Lookup.members_index
local name_value = Names.name_value
local put_in = Lookup.put_in
local read_out = Operands.read_out
local readable = TableLiterals.readable
local value_at = Writes.value_at
local values_of = ValueLists.values_of
local Expressions = require("lang.check.expressions")
local Locals = require("lang.check.locals")

local record Assignments
end

--- Returns the type of `object` for a member write, after reporting what it may not be.
local function writable_base(ctx: Ctx, object: Ast.Exp): Type?
  local t = Expressions.expr(ctx, object, nil)
  return readable(ctx, object, t, "it has no member to write")
end

--- Returns whether `target` in `s` gives the module's table its field, as a `function M.f(...)` statement does. This
--- holds when all of these are true:
--- - `s` is a chunk-level statement, so it runs once as the module loads, before the last `return M` hands the table
---   to `require`.
--- - No `return` of the chunk has been passed that may hand the table out earlier.
--- - `M` is the exact local that `return M` returns, not another name that may hold another table.
--- - No earlier statement (an assignment or `function M.f(...)`) has given the field.
---
--- The value is still checked against the field's type. A read of the field above `s` as the module loads is
--- `static_before_definition` ([`assign_statement`]).
local function inits_module(ctx: Ctx, s: Ast.Assign, target: Ast.Field): boolean
  local object = target.object
  if not (ctx.top[s.id] == true and not ctx.handed and (object.kind == "Name") and object.binding ~= nil and
      object.binding == ctx.module_table and ctx.initialized[target.name] ~= true) then
    return false
  end
  ctx.initialized[target.name] = true
  return true
end

--- Returns the field type for writing `name` on a value of union `base`. Every member must be a record or class that
--- declares `name` as `mut` with the same type. Returns nil if any member does not.
local function union_field(ctx: Ctx, base: Types.Union, name: string): Type?
  local want: Type? = nil
  for _, member in ipairs(base.members) do
    if not ((member.tag == "named") and (member.decl.kind == "record" or member.decl.kind == "class")) then
      return nil
    end
    local list = member_types(ctx, member, name)
    local field = if list ~= nil then list[1] else nil end
    if field == nil or field.method or not field.mut then
      return nil
    end
    local put = put_in(ctx, member, field.type)
    if want ~= nil and put ~= want then
      return nil
    end
    want = put
  end
  return want
end

--- Reports a field write `target` on union `base` when every member has the field but [`union_field`] refused the
--- write.
local function union_field_fixed(ctx: Ctx, target: Ast.Exp, base: Types.Union)
  report(ctx, "field_fixed", target, subject(ctx, target) .. " is a field of " .. tq(ctx, base) ..
      ", whose members do not all declare it `mut` with one type",
    "narrow the value to one record, then write its `mut` field, or declare the field `mut`, of one type, in " ..
      "every member", { show(ctx, base) })
end

--- Reports a write `target` to field `name` (of type `t`) when `base` does not declare `name` as `mut`.
local function report_fixed(ctx: Ctx, target: Ast.Exp, base: Types.Named, name: string, t: Type)
  local owner = quoted(Naming.owner(base.decl))
  local written = "`mut " .. name .. (if t.open == 0 then ": " .. show(ctx, t) else "" end) .. "`"
  local another = "make a new " .. owner
  report(ctx, "field_fixed", target, quoted(Naming.owner(base.decl) .. "." .. name) .. " is fixed: it is not declared `mut`",
    if Types.shape_record(base.decl) then "declare a record (`local record R ... end`) with " .. written ..
        ", and name it in place of the braces, or " .. another elseif not Naming.fixed(ctx, base.decl.module) then
      "declare " .. written .. " in " .. owner .. ", or " .. another elseif base.value then
      "keep the value in a local of your own: a program does not change what a library holds" else another end,
    { show(ctx, base) })
end

--- Returns the place `target` writes, reporting what may not be written. `target` is the `at`th target of `s`.
--- `removes` is true when `target` is the only target and `s` assigns it a literal nil. An array write that is not an
--- append, or an append when `runs_code` is true, is added to `pending`.
local function place_of_target(ctx: Ctx, s: Ast.Assign, target: Ast.Exp, at: integer, removes: boolean, runs_code: boolean,
                               pending: mut {Pending}): Type?, boolean
  local store = ctx.store
  if (target.kind == "Name") then
    local t = name_value(ctx, target)
    return t, false
  elseif (target.kind == "Field") then
    local base = writable_base(ctx, target.object)
    if base == nil then
      return nil, false
    end
    if (base.tag == "named") then
      local list = member_types(ctx, base, target.name)
      if list == nil or list[1]!.method then
        field_unknown(ctx, target, base, target.name)
        return nil, false
      end
      local field = assert(list[1])
      if Naming.fixed(ctx, base.decl.module) then ctx.given_by[target.id] = base.decl.module end
      local fixed = not field.mut and not inits_module(ctx, s, target)
      if fixed and Types.inferred_record(base.decl) then
        TableLiterals.fixed(ctx, target, base, target.name)
      elseif fixed then
        report_fixed(ctx, target, base, target.name, field.type)
      end
      local want = put_in(ctx, base, field.type)
      local value = s.values[at]
      if ctx.quiet == 0 and want.tag ~= "any" and (value == nil or not Locals.literal_kind(value)) then
        ctx.boundaries[target.id] = { id = s.id, role = "field", name = Types.decl_name(base.decl) .. "." .. target.name,
          param = at, owner = "", type = want, optional = false, at = Lexer.offset(ctx.tokens, s.first),
          y = Lexer.y(ctx.tokens, s.first) }
      end
      return want, false
    end
    if (base.tag == "union") then
      local want = union_field(ctx, base, target.name)
      if want ~= nil then
        local value = s.values[at]
        if ctx.quiet == 0 and want.tag ~= "any" and (value == nil or not Locals.literal_kind(value)) then
          ctx.boundaries[target.id] = { id = s.id, role = "field", name = "(" .. show(ctx, base) .. ")." .. target.name,
            param = at, owner = "", type = want, optional = false, at = Lexer.offset(ctx.tokens, s.first),
            y = Lexer.y(ctx.tokens, s.first) }
        end
        return want, false
      end
    end
    if (base.tag == "map") and base.mut and Context.field_of_map(ctx, target) and
        below(ctx, store:atom("string"), base.key) then
      return base.value, true
    end
    local read = member_read(ctx, target, base, target.name)
    ctx.cands, ctx.cand_node = nil, nil
    if (base.tag == "map") then
      -- For `m.name = v`, treated as a map field ([`Fields.member_read`]), the place is the value for that key.
      local value = if below(ctx, store:atom("string"), base.key) then Context.kept(ctx, target, base.value) else ctx.invalid end
      if value.tag == "invalid" then return nil, false end
      if not base.mut then
        report(ctx, "view_written", target, subject(ctx, target.object) .. " is a view " .. tq(ctx, base) .. ", so " ..
            subject(ctx, target) .. " cannot be assigned", Naming.declare_mut(ctx, target.object, "mut " .. show(ctx, base)),
          { show(ctx, base) }, nil, Writes.view_rewrite(ctx, target.object),
          Writes.view_cause(ctx, target.object, "mut " .. show(ctx, base)))
      end
      return value, true
    elseif read.tag ~= "invalid" then
      if (base.tag == "union") then
        union_field_fixed(ctx, target, base)
      else
        -- A string's functions are the library's.
        report(ctx, "field_fixed", target, subject(ctx, target) .. " is a field of " .. tq(ctx, base) ..
            ", which is fixed: only a record's `mut` field is written",
          "narrow the value to one record, then write its `mut` field", { show(ctx, base) })
      end
    end
    return nil, false
  elseif (target.kind == "Index") then
    local base = writable_base(ctx, target.object)
    if base == nil then
      local _ = Expressions.expr(ctx, target.key, nil)
      return nil, false
    end
    local owner = subject(ctx, target.object)
    if (base.tag == "array") then
      local k = Expressions.expr(ctx, target.key, store.integer)
      local _ = key_ok(ctx, target.key, k, store.integer, owner)
      local integral = below(ctx, k, store.integer)
      if not base.mut then
        if (removes and Writes.is_length_of(target.key, target.object)) or
            (Writes.is_append(target) and not (runs_code and Writes.may_shorten(ctx, target.object, s))) then
          report(ctx, "view_written", target, owner .. " is a view " .. tq(ctx, base) .. ", so " .. subject(ctx, target) ..
              " cannot be assigned",
            Naming.declare_mut(ctx, target.object, "mut " .. show(ctx, base)) .. read_out(ctx, target, base),
            { show(ctx, base) }, nil, Writes.view_rewrite(ctx, target.object),
            Writes.view_cause(ctx, target.object, "mut " .. show(ctx, base)))
        else
          -- The values say whether the write may leave a hole, which is an `array_hole` beside this error: see below.
          pending[#pending + 1] = { target = target, at = at, owner = owner, base = base, view = true, integral = integral }
        end
      elseif removes and Writes.is_length_of(target.key, target.object) then
        -- Removing the last element leaves no hole. With multiple targets, another target may write past the
        -- shortened length (`t[#t], t[#t + 1] = nil, v`).
        return base.element, true
      elseif not Writes.is_append(target) or (runs_code and Writes.may_shorten(ctx, target.object, s)) then
        pending[#pending + 1] = { target = target, at = at, owner = owner, base = base, view = false, integral = integral }
      end
      return base.element, false
    elseif (base.tag == "map") then
      local k = Expressions.expr(ctx, target.key, base.key)
      local _ = key_ok(ctx, target.key, k, base.key, owner)
      if not base.mut then
        report(ctx, "view_written", target, owner .. " is a view " .. tq(ctx, base) .. ", so " .. subject(ctx, target) ..
            " cannot be assigned",
          Naming.declare_mut(ctx, target.object, "mut " .. show(ctx, base)) .. read_out(ctx, target, base),
          { show(ctx, base) }, nil, Writes.view_rewrite(ctx, target.object),
          Writes.view_cause(ctx, target.object, "mut " .. show(ctx, base)))
      end
      return base.value, true
    elseif (base.tag == "named") and (base.decl.kind == "record" or base.decl.kind == "class") then
      local k = Expressions.expr(ctx, target.key, nil)
      if k.tag == "invalid" then
        return nil, false
      end
      local names = key_names(target.key, k)
      local index = members_index(ctx, base.decl, base.value)
      local part = if names == nil and index ~= nil and below(ctx, k, store.integer) then index.array else nil end
      if part ~= nil and index ~= nil and index.array_mut then
        -- A `mut` array part is written as a `mut {T}` is: a write that may leave a hole waits for the values.
        local element = put_in(ctx, base, part)
        if removes and Writes.is_length_of(target.key, target.object) then
          return element, true
        elseif not Writes.is_append(target) or (runs_code and Writes.may_shorten(ctx, target.object, s)) then
          local array = store:array(element, true)
          pending[#pending + 1] = { target = target, at = at, owner = owner, base = array, view = false, integral = true }
        end
        return element, false
      elseif part ~= nil then
        report(ctx, "view_written", target, subject(ctx, target) .. " writes the array part of " .. tq(ctx, base) ..
            ", which is a view",
          "declare the array part of " .. quoted(Types.decl_name(base.decl)) .. " `mut` (`is mut {T}`), or keep the " ..
            "elements in a field declared `mut {T}`", { show(ctx, base) })
        return nil, false
      end
      local only: string? = if names ~= nil and #names == 1 then names[1] else nil end
      if only ~= nil then
        local list = member_types(ctx, base, only)
        local field = if list ~= nil then list[1] else nil end
        if field ~= nil and not field.method then
          local fixed = not field.mut
          if fixed and Types.inferred_record(base.decl) then
            TableLiterals.fixed(ctx, target, base, only)
          elseif fixed then
            report_fixed(ctx, target, base, only, field.type)
          end
          return put_in(ctx, base, field.type), false
        end
        field_unknown(ctx, target.key, base, only)
        return nil, false
      end
      report(ctx, "record_index", target, subject(ctx, target.key) .. " is " .. tq(ctx, k) .. ", which names no one field of " ..
          tq(ctx, base) .. ": a record is not a map",
        "write the field (`" .. text_of(ctx, target.object) .. ".field = v`), or index a `{K: V}`", { show(ctx, k) })
      return nil, false
    end
    local k = Expressions.expr(ctx, target.key, nil)
    local names = if base.tag == "union" then key_names(target.key, k) else nil end
    local only = if names ~= nil and #names == 1 then names[1] else nil end
    if base.tag == "union" and only ~= nil then
      -- `u["x"] = v` is `u.x = v`.
      local want = union_field(ctx, base, only)
      if want ~= nil then
        return want, false
      end
      local read = member_read(ctx, target, base, only)
      ctx.cands, ctx.cand_node = nil, nil
      if read.tag ~= "invalid" then
        union_field_fixed(ctx, target, base)
      end
      return nil, false
    end
    report(ctx, "not_indexable", target, owner .. " is " .. tq(ctx, base) .. ", which has no elements to write",
      "write an element of an array or a map, or a field of a record", { show(ctx, base) })
    return nil, false
  end
  return nil, false
end

local function check_assignment(ctx: Ctx, s: Ast.Assign): Values?
  local named: mut {integer: boolean} = {}
  for _, target in ipairs(s.targets) do
    local id: integer? = nil
    if (target.kind == "Name") then
      id = target.binding
    end
    -- A name that begins with `_` discards the value, so there is no order to leave open.
    if id ~= nil and (target.kind == "Name") and target.text:sub(1, 1) == "_" then
      id = nil
    end
    if id ~= nil and named[id] == true then
      report(ctx, "assign_repeated", target, subject(ctx, target) .. " is assigned twice by one statement, and Lua leaves " ..
          "the order of the two open",
        "assign " .. subject(ctx, target) .. " once, or in two statements in the order you mean")
    elseif id ~= nil then
      named[id] = true
    end
  end
  local outer_assigning = ctx.assigning
  ctx.assigning = named
  local wants: mut {integer: Type} = {}
  local deletes: mut {integer: boolean} = {}
  local pending: mut {Pending} = {}
  local first = s.values[1]
  local removes = #s.targets == 1 and #s.values == 1 and first ~= nil and peel(first).kind == "Nil"
  local runs_code = Writes.runs_code(s)
  -- The first store into an empty table with no type gives it one: the value is checked first, with no type expected.
  local early: Values? = nil
  local placed: mut {integer: boolean} = {}
  local function place(i: integer, target: Ast.Exp)
    placed[i] = true
    -- The first store in a local given `nil` alone gives it a type, so the value is checked with none expected.
    if Unfilled.waits(ctx, target) ~= nil then return end
    local want, deleting = place_of_target(ctx, s, target, i, removes, runs_code, pending)
    if want ~= nil then
      wants[i] = want
      deletes[i] = deleting
    end
  end
  local stores = Unfilled.stores(ctx, s)
  if #stores > 0 then
    local function key_of(into: Ast.Exp): function(): Type
      return function(): Type
        return if (into.kind == "Index") then Expressions.quiet_key(ctx, into.key) else ctx.store:atom("string") end
      end
    end
    -- The other targets say what their values are expected to be.
    local filled: mut {integer: boolean} = {}
    for _, store in ipairs(stores) do
      filled[store.id] = true
    end
    for i, target in ipairs(s.targets) do
      local object = if target.kind == "Index" or target.kind == "Field" then peel(target.object) else nil end
      local bound = if object ~= nil and object.kind == "Name" then object.binding else nil end
      if bound == nil or filled[bound] ~= true then
        place(i, target)
      end
    end
    -- A value may read the table it fills (`counts[k] = (counts[k] or 0) + 1`). While the values are checked, the
    -- table holds what the key says and has no element type yet.
    local held: mut {Unfilled.Store} = {}
    for _, store in ipairs(stores) do
      local into = store.target
      if (into.kind == "Field") then
        -- Its fields are keys from here, in the value too (`c.n = (c.n or 0) + 1` reads one).
        ctx.field_maps[store.id] = true
      end
      local provisional = Unfilled.provisional(ctx, (into.kind == "Index") and Writes.is_append(into), key_of(into))
      -- Another target's key may already have read the local and given it a type or refused it. [`Unfilled.hold`]
      -- types the table as empty, which is false once the statement runs, so another target's value is not checked
      -- with that type.
      if provisional ~= nil and ctx.unfilled[store.id] ~= nil and not Unfilled.named(s, store.id, store.at) then
        Unfilled.hold(ctx, store.id, provisional)
        held[#held + 1] = store
      end
    end
    -- A function in a value that reads its table, a second loop pass, or a call that keeps the table reads what is
    -- stored. The held table type does not show that yet. Such a value is checked first for its type alone, then
    -- checked below like a later store. A value with an error has no type to go by and is reported here.
    local before = ctx.flow
    local asked: Values = { types = {}, tail = nil, lists = nil, last = nil }
    local later = false
    for _, store in ipairs(held) do
      later = later or Unfilled.named(s, store.id, nil)
    end
    if later then
      local muted = ctx.muted
      local asking = ctx.asking
      ctx.asking = true
      Unfilled.quietly(ctx, function()
        asked = values_of(ctx, s.values, wants, nil)
      end)
      ctx.asking = asking
      ctx.flow = before
      later = ctx.muted == muted
    end
    if not later then
      asked = values_of(ctx, s.values, wants, nil)
      early = asked
    end
    for _, store in ipairs(held) do
      Unfilled.release(ctx, store.id, store.lit)
    end
    for _, store in ipairs(stores) do
      local into = store.target
      local given = value_at(ctx, asked, store.at)
      if given == nil then
        Unfilled.fill_store(ctx, store.id, ctx.invalid, true, nil)
      else
        Unfilled.fill_store(ctx, store.id, given, (into.kind == "Index") and Writes.is_append(into), key_of(into))
      end
    end
  end
  for i, target in ipairs(s.targets) do
    if placed[i] ~= true then
      place(i, target)
    end
  end
  local vals = early or values_of(ctx, s.values, wants, nil)
  ctx.assigning = outer_assigning
  -- An append in a statement whose calls run no code of the program (`rows[#rows + 1] = { tostring(i) }`) finds the array as
  -- long as when its key was computed. What a call runs is known once its arguments are typed.
  local runs = false
  for _, target in ipairs(s.targets) do
    runs = runs or Tests.has_call(ctx, target)
  end
  for _, value in ipairs(s.values) do
    runs = runs or Tests.has_call(ctx, value)
  end
  local function leaves_no_hole(p: Pending): boolean
    if not runs and Writes.is_append(p.target) then
      return true
    end
    local written = value_at(ctx, vals, p.at)
    return (not runs and written ~= nil and ValueLists.present(ctx, written) and Tests.overwrites(ctx, p.target, p.base)) or
      Writes.leaves_no_hole(ctx, vals, p)
  end
  for _, p in ipairs(pending) do
    if p.view then
      local owner, base = p.owner, p.base
      local destination = "mut " .. show(ctx, base)
      local plain = destination
      local element = if base.tag == "array" then base.element else nil end
      if element ~= nil and not Writes.is_append(p.target) and not leaves_no_hole(p) then
        -- An append is distinguished below, where its value may run code. A map has no length to append at.
        destination = "mut {integer: " .. show(ctx, element) .. "}"
      end
      report(ctx, "view_written", p.target, owner .. " is a view " .. tq(ctx, base) .. ", so " .. subject(ctx, p.target) ..
          " cannot be assigned", Naming.declare_mut(ctx, p.target.object, destination, destination ~= plain) .. read_out(ctx, p.target, base),
        { show(ctx, base) }, nil, if destination == plain then Writes.view_rewrite(ctx, p.target.object) else nil end,
        Writes.view_cause(ctx, p.target.object, destination))
    end
    if not leaves_no_hole(p) then
      Writes.report_hole(ctx, vals, p, Tests.element_shown(ctx, p.target, p.base))
    end
  end
  local counted = Locals.check_counts(ctx, s, #s.targets, vals, s.values, "target")
  if not counted then
    return nil
  end
  for i, target in ipairs(s.targets) do
    local t = value_at(ctx, vals, i)
    local want = wants[i]
    local waiting = Unfilled.waits(ctx, target)
    if waiting ~= nil and t ~= nil and not Unfilled.store_first(ctx, waiting, t) then
      want = ctx.nil_type
    end
    if t ~= nil and want ~= nil then
      local at = s.values[math.min(i, #s.values)]!
      -- Only a literal nil deletes the key of a map; any other value is one of its value type.
      local written = peel(at)
      if not (deletes[i] == true and (written.kind == "Nil")) then
        ctx.written = if target.kind == "Name" then target else nil end
        ctx.wanted_by = if target.kind == "Field" then ctx.given_by[target.id] or "" else "" end
        local _ = expect(ctx, at, t, want, " in the assignment to " .. subject(ctx, target))
        ctx.written, ctx.wanted_by = nil, ""
      end
    end
  end
  return vals
end

--- Returns the record whose table `R.f` initializes with a declared non-nil field `f` in a chunk-level statement.
--- Returns nil for any other target.
function Assignments.given_to(ctx: Ctx, target: Ast.Field): Decl?
  local object = target.object
  local binding = if (object.kind == "Name") then object.binding else nil end
  local entry = if binding ~= nil then ctx.lowered.entries[binding] else nil end
  local decl = if entry ~= nil then entry.decl else nil end
  local field = if decl ~= nil then Fields.declared(decl, target.name) else nil end
  return if field ~= nil and not nilable(field.type) then decl else nil end
end

--- Records the fields of a record's table that chunk-level statement `s` sets, once its values are evaluated. Later
--- reads during module load then occur after the field is set.
local function given_by(ctx: Ctx, s: Ast.Assign)
  if ctx.top[s.id] ~= true or ctx.load.waiting == 0 then
    return
  end
  for _, target in ipairs(s.targets) do
    local decl = if (target.kind == "Field") then Assignments.given_to(ctx, target) else nil end
    local waiting = if decl ~= nil then ctx.pending[decl] else nil end
    if waiting ~= nil and (target.kind == "Field") and waiting[target.name] == true then
      ctx.load.waiting = ctx.load.waiting - 1
      waiting[target.name] = nil
    end
  end
end

--- Checks an assignment statement. Values are evaluated and checked first, then each assigned local holds a new
--- value. Its flow facts and any path facts from it are cleared ([`Flow.State`]). The local is marked assigned from
--- here on and narrowed to the view of the value's type ([`lang.check.locals.value_narrowing`]).
function Assignments.assign_statement(ctx: Ctx, s: Ast.Assign)
  if ctx.load.waiting > 0 then
    for i, target in ipairs(s.targets) do
      local given = s.values[i]
      if (target.kind == "Name") then
        local binding = target.binding
        if given ~= nil and binding ~= nil then
          LoadOrder.bind(ctx.load, binding, given)
        end
      elseif (target.kind == "Field") then
        local object = target.object
        if given ~= nil and (object.kind == "Name") then
          local base = name_value(ctx, object)
          if (base.tag == "named") and base.value then
            LoadOrder.store(ctx.load, base.decl, target.name, given)
          end
        end
      end
    end
  end
  local reported = untrusted(ctx)
  local vals = check_assignment(ctx, s)
  Locals.check_dropped(ctx, s, #s.targets, if vals ~= nil then vals.lists else nil end, s.values)
  given_by(ctx, s)
  for i, target in ipairs(s.targets) do
    -- A nil at an index may take the last element of an array, whatever name the array has.
    if (target.kind == "Index") then
      local value = s.values[i]
      if value == nil or peel(value).kind == "Nil" then
        ctx.flow = Flow.forget_lengths(ctx.flow)
      end
    end
    local id: integer? = nil
    if (target.kind == "Name") then
      id = target.binding
    end
    if id ~= nil then
      -- The drop is told to a later use only where it took away a test that showed the value was not nil.
      local fact = Flow.fact(ctx.flow, id_key(ctx, id))
      local told = (fact ~= nil and not nilable(fact.type)) or ctx.flow.paths > 0 or next(ctx.flow.lens) ~= nil
      local tokens, at = ctx.tokens, base_of(target).first
      ctx.flow = Flow.assign(ctx.flow, id, if told then Lexer.place(tokens, at) else nil end)
      local v = ctx.scoped.vars[id]
      local declared = ctx.vars[id]
      local t = if vals ~= nil then value_at(ctx, vals, i) else nil end
      if t ~= nil and declared ~= nil and v ~= nil and PLACE_KINDS[v.kind] == true and not v.closure_assigned then
        local given = Locals.value_narrowing(ctx, t, declared)
        if given ~= nil then
          ctx.flow = Flow.narrow(ctx.flow, id_key(ctx, id), given, declared)
        end
      end
    end
  end
  if vals ~= nil and Locals.lists_stand(ctx, s.values[1], reported) then
    Locals.tie_assigned(ctx, s, vals)
  end
end

return Assignments
