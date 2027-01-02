--- The checks of [`lang.declarations`] that read the bodies of other declarations: agreement with an interface, the
--- tags of a union, and the arguments of an instance.

local Ast = require("lang.ast")
local Relation = require("lang.relation")
local Types = require("lang.types")
local type Type = Types.Type
local type Named = Types.Named
local type Decl = Types.Decl
local base_of <const> = Ast.base
local MAX_DEPTH <const> = Types.max_depth
local Declared = require("lang.declared")
local DeclarationState = require("lang.declaration_state")
local type Build = DeclarationState.Build
local type UnionSite = DeclarationState.UnionSite
local type Use = DeclarationState.Use
local type Ctx = DeclarationState.Ctx

local type Requires = Declared.Requires
local type Program = Declared.Program

--- A field or method of a body that supplies what an interface declares under `name`.
local record Supply
  type: Type
  mut: boolean
  omittable: boolean
  method: boolean
end

--- A field an interface inherits from an interface it lists.
local record Inherited
  from: Named
  type: Type
  mut: boolean
  omittable: boolean
end

local record DeclarationChecks
end

local function supplies(body: Types.Body, name: string): {Supply}
  local out: mut {Supply} = {}
  for _, f in ipairs(body.fields) do
    if f.name == name then
      out[#out + 1] = { type = f.type, mut = f.mut == true, omittable = f.omittable == true, method = false }
    end
  end
  for _, m in ipairs(body.methods) do
    if m.name == name then
      out[#out + 1] = { type = m.type, mut = false, omittable = false, method = true }
    end
  end
  return out
end

--- Formats `held` as text, to show how two declarations of the same name differ.
local function inherited_text(display: function(Type): string, held: Inherited): string
  return (if held.mut then "mut " else "" end) .. display(held.type) .. (if held.omittable then " (omittable)" else "" end)
end

--- Whether the program's judge raised because a declaration it reads has no body yet.
local function undefined_message(why: any): boolean
  return tostring(why):find("relation: .* is not defined") ~= nil
end

--- Checks that a declaration agrees with the interfaces it lists. Returns false if a declaration it reads is not
--- defined yet.
local function check_listing(ctx: Ctx, build: Build, names: {{string}}): boolean
  local program = ctx.program
  local store = ctx.store
  local decl = build.decl
  local defined = decl.body
  if defined == nil then
    return true
  end
  local body: Types.Body = defined
  local self_type = build.self_type
  if not ((self_type.tag == "named")) then
    return true
  end
  local box: mut {Relation.Listing} = {}
  local ok, why = pcall(function()
    box[1] = program.judge:listed(self_type)
  end)
  if not ok then
    if undefined_message(why) then
      return false
    end
    error(why, 0)
  end
  local listing = box[1]
  assert(listing, "`listed` returned a listing, since it did not raise")
  local node = build.node
  local binding = DeclarationState.name_of(node)
  local first = if binding ~= nil then base_of(binding).first else base_of(node).first end
  local last = if binding ~= nil then base_of(binding).last else first end
  if not listing.complete then
    DeclarationState.report(ctx, "listing_too_large", first, last, DeclarationState.quoted(decl.name) .. " lists more interfaces, through the ones it lists, " ..
        "than the checker follows, or one that would nest more than " .. tostring(MAX_DEPTH) .. " types deep",
      "list fewer interfaces, or interfaces whose own listings are the same for every argument")
  end
  local is_class = decl.kind == "class"
  local function display(t: Type): string
    return Types.display(t, names)
  end
  -- `inherited` maps each field name to its declaration from the first listed interface that declares it.
  -- `conflicted` marks names that listed interfaces declare differently.
  local inherited: mut {string: Inherited} = {}
  local conflicted: mut {string: boolean} = {}
  for _, x in ipairs(listing.types) do
    local xbody: Types.Body? = nil
    if x.tag == "named" then
      xbody = x.decl.body
    end
    if (x.tag == "named") and xbody ~= nil then
      for _, f in ipairs(xbody.fields) do
        local instance = Relation.as_listed(store, x, f.type, self_type)
        if instance ~= nil then
          local expected: Type = instance
          local found = supplies(body, f.name)
          local at = build.first_of[f.name]
          local where = if at ~= nil then at else node end
          local satisfied = false
          for _, s in ipairs(found) do
            local same = s.type == expected or DeclarationState.tainted(ctx, s.type) or DeclarationState.tainted(ctx, expected)
            if same and s.mut == (f.mut == true) and s.omittable == (f.omittable == true) then
              satisfied = true
              break
            end
            -- A fixed field is only read, so a subtype of the interface's field gives a reader of the interface what
            -- it expects.
            if f.mut ~= true and not s.mut and (f.omittable == true or not s.omittable) then
              local below: mut {boolean} = {}
              local judged, trouble = pcall(function()
                below[1] = program.judge:subtype(s.type, expected)
              end)
              if not judged then
                if undefined_message(trouble) then return false end
                error(trouble, 0)
              end
              if below[1] == true then
                satisfied = true
                break
              end
            end
          end
          if not satisfied then
            local xname = DeclarationState.quoted(display(x))
            local mine = DeclarationState.quoted(decl.name .. "." .. f.name)
            local s = found[1]
            if s == nil then
              if not Relation.brought_in(store, decl, f, instance, self_type) then
                local shown_type: Type = expected
                if f.omittable == true then
                  shown_type = store:non_nil(expected)
                end
                DeclarationState.report(ctx, "interface_disagrees", first, last, DeclarationState.quoted(decl.name) .. " lists " .. xname ..
                    " but has no " .. (if is_class then "field or method " else "field " end) .. DeclarationState.quoted(f.name),
                  "declare " .. (if f.mut == true then "`mut " else "`" end) .. f.name .. (if f.omittable == true then "?" else "" end) ..
                    (if DeclarationState.tainted(ctx, shown_type) then "" else ": " .. display(shown_type) end) .. "` in " .. DeclarationState.quoted(decl.name) ..
                    ", as " .. xname .. " declares it" ..
                    (if is_class and (expected.tag == "fn") and f.mut ~= true then " (or write the method `function " .. f.name .. "(self, ...)` of that type)" else "" end),
                  if DeclarationState.tainted(ctx, expected) then {} else { display(expected) } end)
              else
                -- A declaration that omits a field inherits it from the interfaces it lists, so those interfaces must
                -- declare it the same way.
                local held = inherited[f.name]
                if held == nil then
                  inherited[f.name] = { from = x, type = expected, mut = f.mut == true, omittable = f.omittable == true }
                elseif not (held.type == expected or DeclarationState.tainted(ctx, held.type) or DeclarationState.tainted(ctx, expected)) or
                    held.mut ~= (f.mut == true) or held.omittable ~= (f.omittable == true) then
                  -- If one interface lists the other, their agreement is already checked where it declares the field.
                  local chained = false
                  for _, above in ipairs(program.judge:listed(x).types) do
                    chained = chained or above == held.from
                  end
                  for _, above in ipairs(program.judge:listed(held.from).types) do
                    chained = chained or above == x
                  end
                  if conflicted[f.name] ~= true and not chained then
                    conflicted[f.name] = true
                    local one = DeclarationState.quoted(display(held.from) .. "." .. f.name)
                    local other = DeclarationState.quoted(display(x) .. "." .. f.name)
                    DeclarationState.report(ctx, "interface_disagrees", first, last, DeclarationState.quoted(decl.name) .. " lists " ..
                        DeclarationState.quoted(display(held.from)) .. " and " .. xname .. ", which declare " .. DeclarationState.quoted(f.name) ..
                        " differently, as " .. DeclarationState.quoted(inherited_text(display, held)) .. " and " ..
                        DeclarationState.quoted(inherited_text(display, { from = x, type = expected, mut = f.mut == true,
                          omittable = f.omittable == true })) .. ", so " .. DeclarationState.quoted(decl.name .. "." .. f.name) .. " has no single type",
                      "change " .. other .. " to " .. DeclarationState.quoted(inherited_text(display, held)) .. " to match " .. one ..
                        ", or change " .. one .. " to match it, or list only one of the two in " .. DeclarationState.quoted(decl.name),
                      if DeclarationState.tainted(ctx, held.type) then {} else { display(held.type), display(expected) } end)
                  end
                end
              end
            elseif not (s.type == expected or DeclarationState.tainted(ctx, s.type) or DeclarationState.tainted(ctx, expected)) then
              DeclarationState.report_at(ctx, "interface_disagrees", where, mine .. " is " .. DeclarationState.quoted(display(s.type)) .. ", but " ..
                  xname .. " declares it as " .. DeclarationState.quoted(display(expected)),
                "change " .. mine .. " to " .. DeclarationState.quoted(display(expected)) ..
                  (if f.mut == true then ": a type that lists an interface declares a `mut` field with exactly the interface's type" else
                    ": a type that lists an interface declares a fixed field with the interface's type or one below it" end),
                { display(s.type), display(expected) })
            elseif s.mut ~= (f.mut == true) then
              DeclarationState.report_at(ctx, "interface_disagrees", where, mine .. " is " .. (if s.mut then "mut" else "fixed" end) .. ", but " ..
                  xname .. " declares it " .. (if f.mut == true then "`mut`" else "fixed" end),
                if f.mut == true then "declare `mut " .. f.name .. "` in " .. DeclarationState.quoted(decl.name) .. ", as " .. xname .. " does" else
                  "remove `mut` from " .. mine .. ", as " .. xname .. " declares it fixed" end)
            else
              DeclarationState.report_at(ctx, "interface_disagrees", where, mine .. " is " .. (if s.omittable then "omittable" else "required" end) ..
                  ", but " .. xname .. " declares it " .. (if f.omittable == true then "omittable (`" .. f.name .. "?:`)" else "required" end),
                if f.omittable == true then "write `" .. f.name .. "?:` in " .. DeclarationState.quoted(decl.name) .. ", as " .. xname .. " does" else
                  "remove the `?` after " .. DeclarationState.quoted(f.name) .. " in " .. DeclarationState.quoted(decl.name) .. ", as " .. xname .. " declares it required" end)
            end
          end
        end
      end
    end
  end
  return true
end

function DeclarationChecks.queue_checks(ctx: Ctx, build: Build, names: {{string}})
  -- A schema's class holds the members of the class it lists as they are.
  if #build.supers == 0 or build.schema ~= nil then
    return
  end
  ctx.checks[#ctx.checks + 1] = function(): boolean
    return check_listing(ctx, build, names)
  end
end

--- Returns the enum values of a tag `field`, or nil and a boolean indicating whether the enum is not defined yet. A
--- tag may have several values: testing for any of them selects its member, as long as no other member has that value
--- ([`check_union`]).
local function tag_values(field: Types.Field): {string}?, boolean
  local t = field.type
  if field.mut == true or field.omittable == true or not ((t.tag == "named")) or t.decl.kind ~= "enum" then
    return nil, false
  end
  local body = t.decl.body
  if body == nil then
    return nil, true
  end
  if #body.values == 0 then
    return nil, false
  end
  return body.values, false
end

--- Checks that the records of a union have a tag. Returns false where a body is not defined yet.
function DeclarationChecks.check_union(ctx: Ctx, site: UnionSite): boolean
  local records: mut {Named} = {}
  for _, m in ipairs(site.type.members) do
    if (m.tag == "named") and m.decl.kind == "record" then
      records[#records + 1] = m
    end
  end
  if #records < 2 then
    return true
  end
  -- The fields of each record, including those inherited from listed interfaces ([`Declarations.inherited`]).
  local fields_of: mut {Decl: {Types.Field}} = {}
  for _, r in ipairs(records) do
    if r.decl.body == nil then
      return false
    end
    local ok, why = pcall(function()
      fields_of[r.decl] = Declared.fields_of(ctx.store, ctx.program.judge, r.decl)
    end)
    if not ok then
      if undefined_message(why) then
        return false
      end
      error(why, 0)
    end
  end
  -- The members are told in the order their declarations were made, which is the order they are written in a module.
  local position: mut {Decl: integer} = {}
  for i, d in ipairs(ctx.store.list) do
    position[d] = i
  end
  table.sort(records, function(a: Named, b: Named): boolean
    local pa, pb = position[a.decl] or 0, position[b.decl] or 0
    if pa ~= pb then
      return pa < pb
    end
    return Types.display(a, site.names) < Types.display(b, site.names)
  end)
  local function own_names(r: Named): {string}
    local out: mut {string} = {}
    local body = r.decl.body
    if body ~= nil then
      for _, tp in ipairs(body.tparams) do
        out[#out + 1] = tp.name
      end
    end
    return out
  end
  local function shown_of(r: Named): string
    return DeclarationState.quoted(Types.display(r, site.names))
  end
  local first_record = records[1]
  assert(first_record, "`records` holds at least two records here")
  local first_fields = fields_of[first_record.decl] or {}
  -- A name every record has as a tag, and the way the best one fails.
  local failure = ""
  local blamed = ""
  local shared = false
  for _, candidate in ipairs(first_fields) do
    -- An empty name is not a tag ([`Declarations.presence_field`]).
    if candidate.name == "" then
      continue
    end
    local values: mut {string: Named} = {}
    local good = true
    local why = ""
    local everywhere = true
    for _, r in ipairs(records) do
      if Declared.field_named(fields_of[r.decl] or {}, candidate.name) == nil then
        everywhere = false
      end
    end
    shared = shared or everywhere
    for _, r in ipairs(records) do
      local f = Declared.field_named(fields_of[r.decl] or {}, candidate.name)
      if f == nil then
        good = false
        why = shown_of(r) .. " has no field " .. DeclarationState.quoted(candidate.name)
        break
      end
      local own, waiting = tag_values(f)
      if waiting then
        return false
      end
      if own == nil then
        good = false
        why = "the field " .. DeclarationState.quoted(candidate.name) .. " of " .. shown_of(r) .. " is " ..
          (if f.mut == true then "`mut`" elseif f.omittable == true then "omittable" else "typed " .. DeclarationState.quoted(Types.display(f.type, { own_names(r) })) end) ..
          ", and a tag is a fixed field typed by a string literal or one enum"
        break
      end
      for _, value in ipairs(own) do
        local other = values[value]
        if other ~= nil and other ~= r then
          good = false
          why = "both " .. shown_of(other) .. " and " .. shown_of(r) .. " have " ..
            DeclarationState.quoted(candidate.name) .. " = " .. string.format("%q", value)
          break
        end
        values[value] = r
      end
      if not good then
        break
      end
    end
    if good then
      return true
    end
    if failure == "" or candidate.name == "kind" or candidate.name == "type" or candidate.name == "tag" then
      failure = why
      blamed = candidate.name
    end
  end
  -- Otherwise, each record may be identified by a presence field ([`Declarations.presence_field`]), as long as no
  -- other member is a table.
  local present = true
  for _, m in ipairs(site.type.members) do
    if m.tag == "array" or m.tag == "map" or m.tag == "any" or m.tag == "var" or
        ((m.tag == "named") and (m.value or (m.decl.kind ~= "record" and m.decl.kind ~= "enum" and
            m.decl.kind ~= "integer_enum" and m.decl.kind ~= "userdata"))) then
      present = false
    end
  end
  -- Beside another table, a record's own field cannot identify it.
  local alone = present
  local unmarked: Named? = nil
  for _, r in ipairs(records) do
    if Declared.presence_field(ctx.store, ctx.program.judge, records, r) == nil then
      present = false
      unmarked = unmarked or r
    end
  end
  if present then
    return true
  end
  for _, r in ipairs(records) do
    if DeclarationState.tainted(ctx, r) then
      return true
    end
  end
  local listed: mut {string} = {}
  for i, r in ipairs(records) do
    listed[i] = shown_of(r)
  end
  local shown = Types.display(site.type, site.names)
  local reason = if failure ~= "" and shared then "; the closest, " .. DeclarationState.quoted(blamed) .. ", fails because " .. failure else
    "; they share no field" end
  DeclarationState.report_at(ctx, "untagged_union", site.node, "the union " .. DeclarationState.quoted(shown) .. " holds " .. tostring(#records) ..
      " records that have no tag" .. reason,
    "give " .. table.concat(listed, ", ") .. " a fixed field of the same name, typed by a string literal of its own in each " ..
      "(`kind: \"a\"`) or by an enum with values different in each, so that `x.kind == \"...\"` tells them apart" .. (if alone then
        "; or give each a required field no other declares" .. (if unmarked ~= nil then " (" .. shown_of(unmarked) ..
            " has none)" else "" end) .. ", so that `x.<field> ~= nil` does" else "" end),
    { shown })
  return true
end

--- Collects the requirements on a declaration's or alias's type parameters: every place a type parameter is an array
--- element, a map value, or an argument to another declaration that may have its own requirements.
local function scan_requires(roots: {Type}): Requires
  local req: Requires = { dense = {}, flows = {} }
  local seen: mut {string: boolean} = {}
  local function walk(t: Type, level: integer)
    if t.open <= level then
      return
    end
    local mark = tostring(t.id) .. ":" .. tostring(level)
    if seen[mark] == true then
      return
    end
    seen[mark] = true
    if (t.tag == "array") then
      local e = t.element
      if (e.tag == "var") and e.depth == level then
        req.dense[e.index + 1] = true
      end
      walk(e, level)
    elseif (t.tag == "map") then
      local k, v = t.key, t.value
      if (v.tag == "var") and v.depth == level then
        req.dense[v.index + 1] = true
      end
      walk(k, level)
      walk(v, level)
    elseif (t.tag == "named") then
      for i, a in ipairs(t.args) do
        if (a.tag == "var") and a.depth == level then
          req.flows[#req.flows + 1] = { to = t.decl, from = a.index, into = i - 1 }
        end
        walk(a, level)
      end
    elseif (t.tag == "union") then
      for _, m in ipairs(t.members) do
        walk(m, level)
      end
    elseif (t.tag == "fn") then
      local inner = level + (if #t.tparams > 0 then 1 else 0 end)
      for _, part in ipairs(Types.parts(t)) do
        walk(part, inner)
      end
    end
  end
  for _, root in ipairs(roots) do
    walk(root, 0)
  end
  return req
end

--- Returns the requirements on `decl`'s type parameters, or nil if `decl` has no body yet.
local function requires_of(program: Program, decl: Decl): Requires?
  local held = program.requires[decl]
  if held ~= nil then
    return held
  end
  local body = decl.body
  if body == nil then
    return nil
  end
  local roots: mut {Type} = {}
  for _, f in ipairs(body.fields) do
    roots[#roots + 1] = f.type
  end
  for _, m in ipairs(body.methods) do
    roots[#roots + 1] = m.type
  end
  for _, s in ipairs(body.supers) do
    roots[#roots + 1] = s
  end
  local made = scan_requires(roots)
  local part = body.array
  if part ~= nil and (part.tag == "var") and part.depth == 0 then
    made.dense[part.index + 1] = true
  end
  if part ~= nil then
    local extra = scan_requires({ part })
    for i, flow in ipairs(extra.flows) do
      made.flows[#made.flows + 1] = flow
      local _ = i
    end
  end
  program.requires[decl] = made
  return made
end

--- Whether 0-based parameter `index` in `req` must be dense, or nil if a declaration it passes the parameter to has
--- no body yet. A key is a `Key` bound.
local function must_be_dense(program: Program, req: Requires, index: integer,
                             seen: mut {Decl: mut {string: boolean}}): boolean?
  if req.dense[index + 1] == true then
    return true
  end
  for _, flow in ipairs(req.flows) do
    if flow.from == index then
      local marks: mut {string: boolean} = seen[flow.to] or {}
      seen[flow.to] = marks
      local mark = tostring(flow.into)
      if marks[mark] ~= true then
        marks[mark] = true
        local theirs = requires_of(program, flow.to)
        if theirs == nil then
          return nil
        end
        local r = must_be_dense(program, theirs, flow.into, seen)
        if r == nil or r then
          return r
        end
      end
    end
  end
  return false
end

--- Returns whether `argument` is a subtype of the interface `bound`, or nil if a declaration named by either has no
--- body yet.
local function bound_met(ctx: Ctx, argument: Type, bound: Type): boolean?
  local answer: mut {boolean} = {}
  local ok, why = pcall(function()
    answer[1] = ctx.program.judge:subtype(argument, bound)
  end)
  if ok then
    return answer[1]
  end
  if tostring(why):find("is not defined", 1, true) == nil then
    error(why, 0)
  end
  return nil
end

--- Checks the arguments of a use against what the parameters must be.
function DeclarationChecks.check_use(ctx: Ctx, use: Use): boolean
  local program = ctx.program
  local req: Requires?
  local name = ""
  local alias = use.alias
  local decl = use.decl
  if alias ~= nil then
    local body = alias.type
    if body == nil then
      return true
    end
    req = alias.requires
    if req == nil then
      req = scan_requires({ body })
      alias.requires = req
    end
    name = alias.name
  elseif decl ~= nil then
    req = requires_of(program, decl)
    name = decl.name
  end
  if req == nil then
    return false
  end
  local params: {Types.DeclParam} = {}
  local decl_body = if decl ~= nil then decl.body else nil end
  if alias ~= nil then
    params = alias.tparams
  elseif decl_body ~= nil then
    params = decl_body.tparams
  end
  for i, argument in ipairs(use.args) do
    if not DeclarationState.tainted(ctx, argument) then
      local param = params[i]
      local bound = if param ~= nil then param.bound else nil end
      if bound ~= nil then
        if (argument.tag == "var") then
          -- A type parameter from the enclosing scope meets the bound through its own bound.
          local held = use.held[i]
          local met = if held ~= nil then bound_met(ctx, held, bound) else false end
          if met == nil then
            return false
          elseif not met then
            local shown = Types.display(argument, use.names)
            local wanted = Types.display(bound, use.names)
            DeclarationState.report_at(ctx, "bound_not_met", use.node, DeclarationState.quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                DeclarationState.quoted(wanted) .. ", and " .. DeclarationState.quoted(shown) .. " is a type parameter " ..
                (if held ~= nil then "bounded by " .. DeclarationState.quoted(Types.display(held, use.names)) .. ", which is not below it" else
                  "with no bound" end),
              Types.bound_fix(shown, wanted, if held ~= nil then Types.display(held, use.names) else nil end), { shown })
          end
        end
        -- A built-in bound holds atoms, named types and type parameters. A union, optional, collection or function
        -- containing enclosing type variables meets no built-in bound, whatever those variables are.
        if Types.builtin_bound(bound) and argument.open > 0 and not (argument.tag == "var") and
            not (bound.tag == "Key" and Types.keys_a_map(argument)) and
            not (bound.tag == "Some" and Types.present(argument)) then
          local shown = Types.display(argument, use.names)
          DeclarationState.report_at(ctx, if bound.tag == "Key" then "key_type" else "bound_not_met" end, use.node, DeclarationState.quoted(name) ..
              " bounds its type parameter " .. tostring(i) .. " by " .. DeclarationState.quoted(bound.tag) .. ", and " .. DeclarationState.quoted(shown) ..
              " is not " .. Types.bound_meets(bound.tag) .. ", whatever its type parameters are",
            "pass " .. Types.bound_meets(bound.tag), { shown })
        end
        -- A type containing enclosing type variables stays unchecked until it is instantiated.
        if argument.open == 0 then
          local met = bound_met(ctx, argument, bound)
          if met == nil then
            return false
          elseif not met then
            local shown = Types.display(argument, use.names)
            if bound.tag == "Key" then
              local refused = DeclarationState.key_refusal(argument)
              local code: Declared.Code = if refused ~= nil then refused else "key_type" end
              DeclarationState.report_at(ctx, code, use.node, DeclarationState.quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by `Key`, so " ..
                  DeclarationState.quoted(shown) .. " would key a map by " .. (if code == "float_key" then "a float" else
                    DeclarationState.key_word(argument, use.names) end),
                if code == "float_key" then "pass `integer`, and convert a float with `math.tointeger(n)` or `math.floor(n)`" else
                  "pass " .. Types.bound_meets("Key") end, { shown })
            elseif Types.builtin_bound(bound) then
              DeclarationState.report_at(ctx, "bound_not_met", use.node, DeclarationState.quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                  DeclarationState.quoted(bound.tag) .. ", and " .. DeclarationState.quoted(shown) .. (if bound.tag == "Numeric" then " is not `integer` or " ..
                      "`number`" elseif bound.tag == "Some" then " may be nil" else " is not a type whose values are all " ..
                      "numbers or all strings, nor a class that declares `__lt` and `__le`" end),
                "pass " .. Types.bound_meets(bound.tag), { shown })
            else
              local r = ctx.program.judge:refuse(argument, bound)
              local field = if r ~= nil then r.field else nil end
              local lacking = if field ~= nil then (if field.mut == true then "mut " else "" end) .. field.name ..
                  (if field.omittable == true then "?" else "" end) .. ": " .. Types.display(if field.omittable == true then
                    ctx.store:non_nil(field.type) else field.type end, use.names) else nil end
              DeclarationState.report_at(ctx, "bound_not_met", use.node, DeclarationState.quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                  DeclarationState.quoted(Types.display(bound, use.names)) .. ", and " .. DeclarationState.quoted(shown) ..
                  (if lacking ~= nil then " has no field " .. DeclarationState.quoted(lacking) .. " as it declares" else
                    " neither lists it nor has its fields" end),
                (if lacking ~= nil then "declare `" .. lacking .. "` in " .. DeclarationState.quoted(shown) .. ", as the interface does" else
                  "declare the fields of " .. DeclarationState.quoted(Types.display(bound, use.names)) .. " in " .. DeclarationState.quoted(shown) end) ..
                  ", or pass a type that has them", { shown })
            end
          end
        end
      end
      local dense = must_be_dense(program, req, i - 1, {})
      if dense == nil then
        return false
      end
      if dense and Declared.nilable(argument) then
        local shown = Types.display(argument, use.names)
        DeclarationState.report_at(ctx, "array_of_optional", use.node, DeclarationState.quoted(name) .. " holds its type parameter " .. tostring(i) ..
            " in an array or as the value of a map, so " .. DeclarationState.quoted(shown) .. " would make elements that may be nil",
          "pass " .. DeclarationState.quoted(Types.display(ctx.store:non_nil(argument), use.names)) .. ", which is not optional; an array is dense, " ..
            "and a map's missing key already returns nil", { shown })
      end
    end
  end
  return true
end

return DeclarationChecks
