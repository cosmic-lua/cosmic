--- What the checker makes of a `return`, against what its function declares.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local Types = require("lang.types")
local type Type = Types.Type
local type Alt = Types.Alt
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local below = Context.below
local nilable = Context.nilable
local peel = Ast.peel
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local tq = Context.tq
local Refusals = require("lang.check.refusals")
local ValueLists = require("lang.check.values")
local Returned = require("lang.check.returned")
local Calls = require("lang.check.calls")
local expect = Refusals.expect
local plural = Calls.plural
local values_of = ValueLists.values_of
local Locals = require("lang.check.locals")

local record Returns
end

--- Lists the values of `return` `s` that a checked run checks ([`Check.Boundary`]). Each non-literal value is paired
--- with `wants`, the type expected at its position in the return lists of `owner`. A trailing call or `...` is
--- omitted because it may return multiple values.
local function returned_boundaries(ctx: Ctx, s: Ast.Return, wants: {integer: Type}, owner: string)
  local n = #s.values
  local last = s.values[n]
  if last ~= nil and (last.kind == "Call" or last.kind == "MethodCall" or last.kind == "Vararg") then
    n = n - 1
  end
  local at, y = Lexer.offset(ctx.tokens, s.first), Lexer.y(ctx.tokens, s.first)
  for i = 1, n do
    local e, want = s.values[i], wants[i]
    if e ~= nil and want ~= nil and want.tag ~= "any" and not Locals.literal_kind(e) then
      ctx.boundaries[e.id] = { id = s.id, role = "return", name = "", param = i, owner = owner, type = want,
        optional = false, at = at, y = y }
    end
  end
end

local function check_return(ctx: Ctx, s: Ast.Return)
  -- A `return` is walked inside a function or the chunk, each of which has its frame.
  local frame = ctx.frames[#ctx.frames]!
  if frame.chunk then
    local returned = values_of(ctx, s.values, nil, nil)
    local first, value = returned.types[1], s.values[1]
    if ctx.input.entry == true and first ~= nil and value ~= nil then
      -- Required here, not at the top, where the main chunk holds as many locals as it may.
      require("lang.check.entry").returned(ctx, value, first)
    end
    local info = ctx.program.modules[ctx.input.module]
    local ok = #s.values == 0 or (info ~= nil and (info.export ~= nil or info.value ~= nil))
    if not ok then
      report(ctx, "export_not_declared", s, "this module returns " .. subject(ctx, s.values[1]!) .. ", which no declaration describes",
        "return a record, class, interface or enum of the module, or a local declared with its type" ..
          (if ctx.input.entry == true then "; a file run sets its exit code with `return function(argv: {string}): integer`" else "" end))
    end
    return
  end
  local alts = frame.alts
  local n = #s.values
  if #alts == 0 then
    local _ = values_of(ctx, s.values, nil, nil)
    report(ctx, "return_unexpected", s, "this function is declared `never` and cannot return",
      "end it with `error(...)`, or declare the return list")
    return
  end
  -- What each position wants: the item of the one list that has the length, else the union of those that have it.
  local wants: mut {integer: Type} = {}
  local rest_want: Type? = nil
  local candidates: mut {Alt} = {}
  for _, alt in ipairs(alts) do
    if #alt.items == n or (#alt.items < n and alt.tail ~= nil) or (#alt.items > n) then
      candidates[#candidates + 1] = alt
    end
  end
  for i = 1, n do
    local types: mut {Type} = {}
    for _, alt in ipairs(candidates) do
      local item = alt.items[i] or alt.tail
      if item ~= nil then
        types[#types + 1] = item
      end
    end
    if #types > 0 then
      wants[i] = if #types == 1 then types[1] else ctx.store:union(types) end
    end
  end
  for _, alt in ipairs(candidates) do
    if alt.tail ~= nil then
      rest_want = alt.tail
    end
  end
  if frame.declared and ctx.quiet == 0 then
    -- A `return` of names only passes values on, as `return fd, why, errno` does for
    -- `(integer) | (nil, string, integer)`. At runtime, a shorter list appears as the longer list padded with nils
    -- (`fd, nil, nil` for the first). Each position therefore allows the union across every list: its item, its tail,
    -- or nil past its end. A `return` with any other expression (`return nil, why, errno`) is held to lists of its
    -- length.
    local names = n > 0
    for _, e in ipairs(s.values) do
      if e.kind ~= "Name" then names = false end
    end
    local bounds: mut {integer: Type} = wants
    if names then
      bounds = {}
      for i = 1, n do
        local types: mut {Type} = {}
        for _, alt in ipairs(alts) do
          types[#types + 1] = alt.items[i] or alt.tail or ctx.nil_type
        end
        bounds[i] = if #types == 1 then types[1] else ctx.store:union(types) end
      end
    end
    returned_boundaries(ctx, s, bounds, frame.owner)
  end
  local vals = values_of(ctx, s.values, wants, rest_want)
  if #candidates > 1 then
    -- A boolean written as the value tells the lists apart: `true` and `false` are types of their own here.
    for i, e in ipairs(s.values) do
      local literal = peel(e)
      if (literal.kind == "Boolean") and vals.types[i] == ctx.store.boolean then
        Calls.replace_type(vals.types, i, ctx.store:atom(if literal.value then "true" else "false" end))
      end
    end
  end
  local last = s.values[n]
  local several = vals.lists
  local given: mut {Alt} = {}
  if several == nil then
    given[1] = { items = { table.unpack(vals.types) }, tail = vals.tail }
  else
    for _, got in ipairs(several) do
      -- The values before the last one stand ahead of each of its lists.
      local items: mut {Type} = { table.unpack(vals.types) }
      for _, item in ipairs(got.items) do
        items[#items + 1] = item
      end
      given[#given + 1] = { items = items, tail = got.tail }
    end
  end
  Returned.note(ctx, s, given)
  local first_list = alts[1]
  if not frame.declared and #alts == 1 and first_list ~= nil and #first_list.items == 0 and first_list.tail == nil then
    if n > 0 and (several ~= nil or #vals.types > 0 or vals.tail ~= nil) then
      -- Told at the function's end ([`Returned.report`]), once for all its `return`s.
      frame.unsure = true
    end
    return
  end
  if several ~= nil and last ~= nil then
    for _, got in ipairs(given) do
      local fits = false
      for _, alt in ipairs(alts) do
        fits = fits or Returned.fits(ctx, got.items, got.tail, alt)
      end
      if not fits then
        report(ctx, "not_assignable", last, subject(ctx, last) .. " returns a list of values this function does not",
          "return values of one of the lists this function declares")
        break
      end
    end
    return
  end
  if #alts == 1 then
    local alt = alts[1]
    if #alt.items == 0 and alt.tail == nil then
      if #vals.types > 0 or vals.tail ~= nil then
        report(ctx, "return_unexpected", s, "this function returns nothing, and this returns " .. plural(#vals.types, "value"),
          "remove the value")
      end
      return
    end
    local count = #vals.types
    if vals.tail == nil and (count < #alt.items or (count > #alt.items and alt.tail == nil)) then
      -- A last call that returns more values than are left to return is cut to its first by parentheses.
      local cut = ""
      if last ~= nil and (last.kind == "Call" or last.kind == "MethodCall") and n == #alt.items and count > n then
        cut = "; " .. subject(ctx, last) .. " is the last value and returns " .. tostring(count - n + 1) ..
          " values: write `(" .. text_of(ctx, last) .. ")` to return its first value alone"
      end
      local wanted = plural(#alt.items, "value") .. (if alt.tail ~= nil then " or more" else "" end)
      -- Told at the function's end ([`Returned.report`]), with the list that its `return`s would fit.
      if ctx.quiet == 0 then
        local msg = "this returns " .. plural(count, "value") .. ", where the function returns " .. wanted
        frame.miscounted[#frame.miscounted + 1] = { at = s, msg = msg, fix = "return " .. wanted, cut = cut }
      end
      return
    end
    for i, t in ipairs(vals.types) do
      local want = alt.items[i] or alt.tail
      local at = s.values[math.min(i, n)]
      local value, first = alt.items[1], s.values[1]
      if want ~= nil and i == 2 and n == 2 and #alt.items == 2 and t.tag == "nil" and want.tag == "string" and
          value ~= nil and (nilable(value) or value.tag == "boolean") and first ~= nil and first.kind ~= "Nil" and
          at ~= nil then
        -- In a `T?, string` result, the reason is "" on success. `string?` there is the tuple that this convention
        -- replaces.
        local written = text_of(ctx, first)
        if #written > 40 then written = "v" end
        report(ctx, "nil_not_allowed", at, "nil is given as return value 2, the reason of a `" .. show(ctx, value) ..
            ", string` result, where `string` is wanted",
          "a reason is \"\" on success: `return " .. written .. ", \"\"`, and the failure's text beside a failure " ..
            "(`Counts.open` in `cosmic docs project` shows one)")
      elseif want ~= nil and at ~= nil then
        local _ = expect(ctx, at, t, want, " as return value " .. tostring(i))
      end
    end
    local tail = vals.tail
    if tail ~= nil and tail.tag ~= "invalid" and last ~= nil then
      -- The `T...` the last value ends in: the values it gives are what follows, and any of them may be missing.
      local maybe = ctx.store:optional(tail)
      local fix = "varargs end in nil: test the first value (`local v = ... if v == nil then ... end`) and return it"
      for i, item in ipairs(alt.items) do
        if i <= count then continue end
        if not below(ctx, tail, item) then
          local _ = expect(ctx, last, tail, item, " as return value " .. tostring(i))
          return
        elseif not below(ctx, maybe, item) then
          report(ctx, "nil_not_allowed", last, subject(ctx, last) .. " ends in `" .. show(ctx, tail) .. "...`, so return value " ..
              tostring(i) .. " may be missing, where " .. tq(ctx, item) .. " is wanted",
            fix, { show(ctx, maybe), show(ctx, item) })
          return
        end
      end
      local at = alt.tail
      if at ~= nil then
        local _ = expect(ctx, last, tail, at, " as the values after return value " .. tostring(#alt.items))
      elseif count + 1 > #alt.items then
        report(ctx, "return_arity", last, subject(ctx, last) .. " ends in `" .. show(ctx, tail) ..
            "...`, so this may return more values than the function returns (" .. tostring(#alt.items) .. ")",
          "write `(" .. text_of(ctx, last) .. ")` to return its first value alone, or bind the values to locals and return those")
      end
    end
    return
  end
  for _, alt in ipairs(alts) do
    if Returned.fits(ctx, vals.types, vals.tail, alt) then
      return
    end
  end
  local shown: mut {string} = {}
  for _, t in ipairs(vals.types) do
    shown[#shown + 1] = show(ctx, t)
  end
  -- `return v, nil` where a list is `(T)` alone: the values before the last nils, where they fit a list, are what to return.
  local kept = n
  while kept > 1 and peel(s.values[kept]!).kind == "Nil" do
    kept = kept - 1
  end
  local words: mut {string} = {}
  local types: mut {Type} = {}
  for i, e in ipairs(s.values) do
    local t = vals.types[i]
    if i <= kept and t ~= nil then
      words[#words + 1], types[#types + 1] = text_of(ctx, e), t
    end
  end
  local short = ""
  for _, alt in ipairs(alts) do
    if kept < n and #alt.items == kept and Returned.fits(ctx, types, nil, alt) then
      short = "write `return " .. table.concat(words, ", ") .. "`, with no nil after it, or "
      break
    end
  end
  report(ctx, "return_arity", s, "no list this function returns takes (" .. table.concat(shown, ", ") .. ")",
    short .. "return the values of one of the lists the function declares, `" .. Returned.lists_text(ctx, alts) .. "`")
end

--- Checks a `return` statement against the function's declared return list and ends the flow path.
function Returns.return_statement(ctx: Ctx, s: Ast.Return)
  check_return(ctx, s)
  if ctx.within == 0 then
    ctx.handed = true
  end
  ctx.flow = Flow.dead(ctx.flow)
end

return Returns
