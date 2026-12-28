--- Collects what a function's `return` statements give and reports them together at the end of the function. Produces
--- one return list that fits them all, instead of a separate list for each `return` that the next one would not fit.

local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local String = require("cosmic.string")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Declarations = require("lang.declarations")
local Naming = require("lang.check.naming")
local Operands = require("lang.check.operands")
local type Type = Types.Type
local type Alt = Types.Alt
local type Ctx = Context.Ctx
local type Frame = Context.Frame
local below = Context.below
local nilable = Context.nilable
local peel = Ast.peel
local report = Naming.report
local show = Context.show

local record Returned
end

--- `t` as an item of a return list: a function type stands in parentheses, or the items after it would read as its own.
local function item_text(ctx: Ctx, t: Type): string
  return if t.tag == "fn" then "(" .. show(ctx, t) .. ")" else show(ctx, t) end
end

--- The lists of values `alts` holds, as a program writes them.
function Returned.lists_text(ctx: Ctx, alts: {Alt}): string
  local lists: mut {string} = {}
  for i, alt in ipairs(alts) do
    local items: mut {string} = {}
    for j, t in ipairs(alt.items) do
      items[j] = item_text(ctx, t)
    end
    local tail = alt.tail
    if tail ~= nil then
      items[#items + 1] = show(ctx, tail) .. "..."
    end
    lists[i] = "(" .. table.concat(items, ", ") .. ")"
  end
  return table.concat(lists, " | ")
end
local lists_text = Returned.lists_text

--- Whether `list` fits the return list `alt`: the same number of values, or more with a tail, each below its item.
function Returned.fits(ctx: Ctx, types: {Type}, tail: Type?, alt: Alt): boolean
  local n, m = #types, #alt.items
  if tail == nil then
    if n < m or (n > m and alt.tail == nil) then
      return false
    end
  elseif n > m and alt.tail == nil then
    return false
  end
  for i, t in ipairs(types) do
    local want = alt.items[i] or alt.tail
    if want == nil or not below(ctx, t, want) then
      return false
    end
  end
  if tail ~= nil then
    local rest = ctx.store:optional(tail)
    for i = n + 1, m do
      if not below(ctx, rest, alt.items[i]!) then
        return false
      end
    end
    local at = alt.tail
    if at ~= nil and not below(ctx, tail, at) then
      return false
    end
  end
  return true
end

--- Whether the call `node` invokes a function in this module that returns values without declaring a return list. Its
--- type `f` therefore returns nothing, so what the call returns is not known.
function Returned.unlisted(ctx: Ctx, node: Ast.Node, f: Types.Fn): boolean
  local only = f.rets[1]
  if #f.rets ~= 1 or only == nil or #only.items > 0 or only.tail ~= nil then return false end
  local scoped = ctx.scoped
  if node.kind == "MethodCall" then return scoped.unlisted_members[node.name] == true end
  if node.kind ~= "Call" then return false end
  local callee = peel(node.callee)
  if callee.kind == "Field" then return scoped.unlisted_members[callee.name] == true end
  local id = if callee.kind == "Name" then callee.binding else nil end
  return id ~= nil and scoped.unlisted[id] == true
end

--- Keeps `lists`, what the `return` `s` gives, for the end of its function. A quiet walk reports nothing, and keeps none.
function Returned.note(ctx: Ctx, s: Ast.Return, lists: {Alt})
  if ctx.quiet > 0 then return end
  local frame = ctx.frames[#ctx.frames]!
  local spelled: mut {Alt} = {}
  for _, alt in ipairs(lists) do
    local items: mut {Type} = {}
    for i, t in ipairs(alt.items) do
      local e = s.values[i]
      local literal = if e ~= nil then peel(e) else nil end
      -- A boolean written as the value tells the lists apart.
      items[#items + 1] = if literal ~= nil and literal.kind == "Boolean" then
        ctx.store:atom(if literal.value then "true" else "false" end) else t end
    end
    spelled[#spelled + 1] = { items = items, tail = alt.tail }
  end
  frame.returned[#frame.returned + 1] = { at = s, lists = spelled }
end

--- Whether every type of `alt` is known.
local function known(alt: Alt): boolean
  for _, t in ipairs(alt.items) do
    if t.tag == "invalid" or t.tag == "never" then return false end
  end
  local tail = alt.tail
  return tail == nil or tail.tag ~= "invalid"
end

--- What the first value of `alt` says of which list it is.
local function head(alt: Alt): string
  local first = alt.items[1]
  local tag = if first == nil then "" else first.tag end
  return if tag == "nil" or tag == "true" or tag == "false" then tag else "value" end
end

--- Whether `a` and `b` have the same number of values and first values that say the same.
local function one_head(a: Alt, b: Alt): boolean
  return #a.items == #b.items and head(a) == head(b)
end

--- Whether `t` is or holds a type that no return list can write:
--- - a table literal with no declared record
--- - a module
--- - a type declared in a function's body (its module has an `@`)
--- - a function that returns several values, which would take the items after it
local function unwritable(t: Type): boolean
  if t.tag == "named" then
    if t.value or Types.shape_record(t.decl) or Types.inferred_record(t.decl) or t.decl.module:find("@", 1, true) ~= nil then
      return true
    end
  elseif t.tag == "fn" then
    local only = t.rets[1]
    if #t.rets > 1 or (only ~= nil and #only.items > 1) then return true end
  end
  for _, part in ipairs(Types.parts(t)) do
    if unwritable(part) then return true end
  end
  return false
end

--- Combines `a` and `b` into one type. Between a declared record and a table literal, returns the record, since the
--- literal is a value of that record.
local function either(ctx: Ctx, a: Type, b: Type): Type
  local store = ctx.store
  if a == b then return a end
  local x, y = store:non_nil(a), store:non_nil(b)
  if x.tag == "named" and y.tag == "named" and unwritable(x) ~= unwritable(y) then
    local held = if unwritable(x) then y else x end
    return if nilable(a) or nilable(b) then store:optional(held) else held end
  end
  return store:union({ a, b })
end

--- Combines `a` and `b` (which have the same number of values) into one list, taking the union at each position.
local function joined(ctx: Ctx, a: Alt, b: Alt): Alt
  local items: mut {Type} = {}
  for i, t in ipairs(a.items) do
    local other = b.items[i] or t
    items[i] = either(ctx, t, other)
  end
  local tail, more = a.tail, b.tail
  return { items = items, tail = if tail == nil then more elseif more == nil or more == tail then tail else
    ctx.store:union({ tail, more }) end }
end

--- Whether `a` and `b` merge into one list whose first value may be nil. Matches `(T)` and `(nil)` as `T?`, and with
--- `plain` ([`reasoned`]) matches `(T, string)` and `(nil, string)` as `T?, string`.
local function one_but_first(a: Alt, b: Alt, plain: boolean): boolean
  if #a.items ~= #b.items or a.tail ~= nil or b.tail ~= nil then return false end
  return #a.items == 1 or (plain and #a.items == 2 and a.items[2] == b.items[2] and (head(a) == "nil" or head(b) == "nil"))
end

--- Returns `lists` with every pair that `same` matches joined into one.
local function gathered(ctx: Ctx, lists: {Alt}, same: function(a: Alt, b: Alt): boolean): {Alt}
  local out: mut {Alt} = {}
  for _, alt in ipairs(lists) do
    local at = 0
    for i, held in ipairs(out) do
      if at == 0 and same(held, alt) then at = i end
    end
    local held = out[at]
    if held == nil then
      out[#out + 1] = alt
    else
      local whole = joined(ctx, held, alt)
      if out[at] ~= nil then out[at] = whole end
    end
  end
  return out
end

--- Whether each `return` of a value among `returned` gives two, the second a written `""`: the values of a `T?, string`,
--- whose reason says something only of a failure ([`lang.syntax_contracts`]).
local function reasoned(returned: {Context.Returning}): boolean
  for _, one in ipairs(returned) do
    local first, second = one.at.values[1], one.at.values[2]
    if first ~= nil and peel(first).kind ~= "Nil" then
      local why = if second ~= nil then peel(second) else nil end
      if #one.at.values ~= 2 or why == nil or why.kind ~= "String" or why.value ~= "" then
        return false
      end
    end
  end
  return true
end

--- Whether a program can declare and return `lists`. A test must tell each pair apart. A first value that may be nil
--- or false must stand alone, or stand before a reason when `plain` is true ([`reasoned`]).
local function declarable(lists: {Alt}, plain: boolean): boolean
  for i, a in ipairs(lists) do
    local first = a.items[1]
    if first ~= nil and #a.items > 1 and first.tag ~= "nil" and (nilable(first) or first.tag == "boolean") and
        not (plain and #a.items == 2) then
      return false
    end
    for j = i + 1, #lists do
      if not Declarations.told_apart(a, lists[j]!, Types.present) then return false end
    end
  end
  return true
end

--- Returns a return list that fits every list in `given`, directly or after testing a first value that may be nil.
--- Returns nil if none fits.
local function united(ctx: Ctx, given: {Alt}, plain: boolean): {Alt}?
  local merged = gathered(ctx, gathered(ctx, given, one_head), function(a: Alt, b: Alt): boolean
    return one_but_first(a, b, plain)
  end)
  if declarable(merged, plain) then return merged end
  local tested: mut {Alt} = {}
  for i, alt in ipairs(merged) do
    local first = alt.items[1]
    tested[i] = alt
    if first ~= nil and first.tag ~= "nil" and nilable(first) then
      local items: mut {Type} = { table.unpack(alt.items) }
      items[1] = ctx.store:non_nil(first)
      tested[i] = { items = items, tail = alt.tail }
    end
  end
  return if declarable(tested, plain) then tested else nil end
end

--- The line of the `return` `s`.
local function line_of(ctx: Ctx, s: Ast.Node): string
  return tostring(Lexer.y(ctx.tokens, s.first))
end

--- "the `return` on line 3", or "the `return`s on lines 3 and 5": the first few of `lines`.
local function on_lines(lines: {string}): string
  if #lines == 1 then return "the `return` on line " .. lines[1]! end
  local most <const> = 4
  local told: mut {string} = {}
  for i = 1, math.min(#lines - 1, most) do
    told[i] = lines[i]!
  end
  return "the `return`s on lines " .. table.concat(told, ", ") .. " and " ..
    (if #lines - 1 > most then String.counted(#lines - most, "more line") else lines[#lines]! end)
end

--- Adds to `out` each type that `t` names of another module, as a program must name it there.
local function add_foreign(ctx: Ctx, t: Type, out: mut {string})
  if t.tag == "named" and t.decl.module ~= ctx.input.module and Naming.require_fix(ctx, t.decl) ~= nil and
      not t.decl.module:find("^%W") and t.decl.module ~= "" then
    local said = "`" .. Types.decl_name(t.decl) .. "` is a type of `" .. t.decl.module .. "`"
    for _, one in ipairs(out) do
      if one == said then return end
    end
    out[#out + 1] = said
  end
  for _, part in ipairs(Types.parts(t)) do
    add_foreign(ctx, part, out)
  end
end

--- What one return list makes of the `return`s of a function.
local record Offer
  --- The list, as a program writes it; nil where a value's type is not known or cannot be written, or no list takes them.
  text?: string
  --- Whether every type is known and no list takes them all.
  torn: boolean
  --- The lines of `return`s that do not fit the list as written:
  --- - `tested`: first value may be nil and needs a test to show it is not nil
  --- - `short`: begins with `nil` and gives another number of values
  --- - `bare`: gives no values
  tested: {string}
  short: {string}
  bare: {string}
  --- What is said of each type in it that another module declares.
  foreign: {string}
end

--- The return list that the `return`s of `frame` would fit ([`united`]).
local function offered(ctx: Ctx, frame: Frame): Offer
  local tested: mut {string} = {}
  local short: mut {string} = {}
  local bare: mut {string} = {}
  local given: mut {Alt} = {}
  local unknown = false
  for _, one in ipairs(frame.returned) do
    for _, alt in ipairs(one.lists) do
      if #alt.items == 0 and alt.tail == nil then
        bare[#bare + 1] = line_of(ctx, one.at)
      elseif known(alt) then
        given[#given + 1] = alt
      else
        unknown = true
      end
    end
  end
  local plain = reasoned(frame.returned)
  local lists = if #given > 0 then united(ctx, given, plain) else nil end
  -- A `return` with no value is a `return nil` where that leaves one list of one value.
  if #bare > 0 and lists ~= nil and #lists == 1 and #lists[1]!.items == 1 then
    given[#given + 1] = { items = { ctx.nil_type } }
    lists = united(ctx, given, plain)
  end
  local none: Offer = { torn = #given > 0 and lists == nil and not unknown, tested = {}, short = {}, bare = bare, foreign = {} }
  if lists == nil then return none end
  local foreign: mut {string} = {}
  for _, alt in ipairs(lists) do
    for _, t in ipairs(alt.items) do
      if unwritable(t) then return none end
      add_foreign(ctx, t, foreign)
    end
    local tail = alt.tail
    if tail ~= nil then
      if unwritable(tail) then return none end
      add_foreign(ctx, tail, foreign)
    end
  end
  for _, one in ipairs(frame.returned) do
    for _, alt in ipairs(one.lists) do
      local first = alt.items[1]
      local fits = first == nil or not known(alt) or not nilable(first)
      for _, list in ipairs(lists) do
        fits = fits or Returned.fits(ctx, alt.items, alt.tail, list)
      end
      if not fits and first ~= nil then
        if first.tag == "nil" then
          short[#short + 1] = line_of(ctx, one.at)
        else
          tested[#tested + 1] = line_of(ctx, one.at)
        end
        break
      end
    end
  end
  local only = lists[1]!
  return { text = if #lists == 1 and #only.items == 1 and only.tail == nil then item_text(ctx, only.items[1]!) else lists_text(ctx, lists) end,
    torn = false, tested = tested, short = short, bare = bare, foreign = foreign }
end

--- Reports the values that the function of `frame` returns with no return list, once, at the first `return` with a
--- value. `ends` is true when control also reaches the function's end.
local function unlisted(ctx: Ctx, frame: Frame, ends: boolean)
  local first: Context.Returning? = nil
  local more: mut {string} = {}
  for _, one in ipairs(frame.returned) do
    if #one.at.values > 0 then
      if first == nil then
        first = one
      else
        more[#more + 1] = line_of(ctx, one.at)
      end
    end
  end
  if first == nil then return end
  local s, lists = first.at, first.lists
  local offer = offered(ctx, frame)
  local text = offer.text
  local fix = Operands.UNDECLARED_RETURN_FIX
  if text ~= nil then
    fix = "declare the return list after the parameters: `): " .. text .. "`, as in `function(): " .. text .. " return ... end`"
    if #offer.foreign > 0 then
      fix = fix .. " (" .. table.concat(offer.foreign, ", ") .. ": name it by the local that holds the module, `Fs.Status`)"
    end
    if #offer.tested > 0 then
      fix = fix .. ", and test the first value of " .. on_lines(offer.tested) .. ", which may be nil, before you return it"
    end
    if #offer.short > 0 then
      fix = fix .. ", and make " .. on_lines(offer.short) .. " give the values of the list that begins with `nil`"
    end
  elseif offer.torn then
    fix = fix .. ", and make each `return` fit it: no one list takes the values that they give now"
  end
  if #offer.bare > 0 then
    fix = fix .. "; give " .. on_lines(offer.bare) .. " a value too (`return nil`, where that is all the list wants)"
  end
  if ends then
    fix = fix .. "; end the function with a `return` too"
  end
  if #more == 0 and Operands.returns_call(s) then
    fix = fix .. Operands.UNDECLARED_CALL_FIX
  end
  local only = lists[1]
  local count = if #lists > 1 or only == nil then "one of " .. tostring(#lists) .. " lists of values" elseif only.tail ~= nil and #only.items == 0 then
    "values" else String.counted(#only.items, "value") end
  report(ctx, "return_unexpected", s, "this function returns nothing, and this returns " .. count ..
      (if #more > 0 then ", as " .. (if #more == 1 then "does " else "do " end) .. on_lines(more) else "" end), fix)
end

--- Reports checks deferred to the end of the function of `frame`: values returned with no return list, and each
--- `return` whose value count differs from its return list. Mismatched `return`s include the list that all the
--- `return`s fit as they are. `ends` is true when control reaches the function's end.
function Returned.report(ctx: Ctx, frame: Frame, ends: boolean)
  if frame.unsure then unlisted(ctx, frame, ends) end
  if #frame.miscounted == 0 then return end
  local offer = offered(ctx, frame)
  local text = offer.text
  local change = if text == nil or #offer.tested + #offer.short + #offer.bare > 0 then "change the declared return list" else
    "declare the list that its `return`s give, `" .. text .. "`" end
  for _, one in ipairs(frame.miscounted) do
    report(ctx, "return_arity", one.at, one.msg, one.fix .. ", or " .. change .. one.cut)
  end
end

return Returned
