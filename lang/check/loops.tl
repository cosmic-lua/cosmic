--- What the checker makes of a loop: its rounds, what flows out of it, and the two kinds of `for`.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local Types = require("lang.types")
local type Type = Types.Type
local type Fn = Types.Fn
local type Alt = Types.Alt
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local type Range = Context.Range
local type Grow = Context.Grow
local type Loop = Context.Loop
local type Lost = Context.Lost
local type Span = Context.Span
local base_of = Context.base_of
local below = Context.below
local nilable = Context.nilable
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local tq = Context.tq
local Refusals = require("lang.check.refusals")
local ValueLists = require("lang.check.values")
local Unfilled = require("lang.check.unfilled")
local Places = require("lang.check.places")
local Writes = require("lang.check.writes")
local Tests = require("lang.check.tests")
local Operands = require("lang.check.operands")
local Calls = require("lang.check.calls")
local Narrowing = require("lang.check.narrowing")
local type Instance = Calls.Instance
local type Prepared = Calls.Prepared
local column = Writes.column
local condition = Narrowing.condition
local expect_argument = Refusals.expect_argument
local first_value = ValueLists.first_value
local merge = Places.merge
local values_of = ValueLists.values_of
local Expressions = require("lang.check.expressions")
local Locals = require("lang.check.locals")

local record Loops
end

--- The most rounds a loop is walked quietly before it gives up what it knows of its places.
local ROUNDS <const> = 6

--- Walks a loop to a fixed point. `walk` takes the head state and returns the back-edge state and the exit state. The
--- head merges the entry and the back edge. A place keeps a fact only if the back edge keeps it too, and a local is
--- unset if it may be. Settling passes report nothing (`ctx.quiet`), then one final pass reports from the settled
--- head. A loop whose entry knows nothing has no head to settle, unless a store inside it may give a local its type
--- ([`Unfilled.start_nil`]).
local function run_loop(ctx: Ctx, entry: Flow.State, walk: function(head: Flow.State): Flow.State, Flow.State): Flow.State
  local head = entry
  if Flow.has_facts(entry) or next(entry.lens) ~= nil or entry.unsets > 0 or ctx.nil_starts_n > 0 then
    local round = 0
    while true do
      round = round + 1
      local back = entry
      local waiting = Unfilled.waiting(ctx)
      Unfilled.quietly(ctx, function()
        back = walk(head)
      end)
      local nxt = merge(ctx, entry, back)
      if round > ROUNDS then
        nxt = Flow.forget(nxt)
      end
      -- A local from before the loop that the pass typed was nil before its store, so another pass reads it as typed.
      -- A local declared in the body starts fresh on each pass.
      if Flow.same(nxt, head) and not Unfilled.filled_since(ctx, waiting) then
        break
      end
      head = nxt
    end
  end
  local _, leaves = walk(head)
  return leaves
end

--- Opens a loop: where its `break`s and `continue`s are met.
local function open_loop(ctx: Ctx, grow?: Grow, span?: Span, lost?: Lost): Loop
  local loop: Loop = { grow = grow, span = span, lost = lost }
  ctx.loops[#ctx.loops + 1] = loop
  return loop
end

--- Closes the loop `loop`. Returns the state its pass ends in (the end of the body, with the `continue`s) and the
--- states its `break`s left in.
local function close_loop(ctx: Ctx, loop: Loop, body_end: Flow.State): Flow.State, Flow.State?
  ctx.loops[#ctx.loops] = nil
  local continues = loop.continues
  local back = body_end
  if continues ~= nil then
    back = merge(ctx, body_end, continues)
  end
  return back, loop.breaks
end

--- Merges `a` and `b`, where `b` may be nil.
local function merge_maybe(ctx: Ctx, a: Flow.State, b: Flow.State?): Flow.State
  if b == nil then
    return a
  end
  return merge(ctx, a, b)
end

--- Returns whether every entry in `pending` (deferred by [`Writes.keeps_length`] for argument typing) may run no
--- program code. That holds for a string method ([`Calls.note_plain`]) or a function in [`Tests.inert_callee`] or
--- [`Tests.quiet_callee`]. Any other call runs program code regardless of its arguments, as does a `ForIn` loop over
--- another iterator or a `<close>` local.
function Loops.may_be_inert(pending: {Ast.Node}): boolean
  -- A comparison (`Binary`) may be inert whatever it compares: its operands' types say ([`Operators.runs`]).
  for _, node in ipairs(pending) do
    if (node.kind == "ForIn") or (node.kind == "Local") or
        ((node.kind == "Call") and not (Tests.quiet_callee(node.callee) or Tests.inert_callee(node.callee))) then
      return false
    end
  end
  return true
end

--- Whether the walk just made found each call in `pending` to run no code of the program (`after_call` of [`lang.check.expressions`]).
function Loops.all_inert(ctx: Ctx, pending: {Ast.Node}): boolean
  for _, node in ipairs(pending) do
    if (node.kind == "Binary") then
      -- Two numbers or two strings compare with no metamethod; a comparison that calls one was noted as it was walked.
      if ctx.runs[node.id] == true then
        return false
      end
    elseif ctx.inert[node.id] ~= true then
      return false
    end
  end
  return true
end

--- Returns the earliest code in `parts` (the body of a loop, or the condition and block of an `if`) that may change
--- the array held by the local `held` or assign the local `var`, or nil if none is found. This is what
--- [`Writes.length_breaker`] finds, or a call or comparison waiting on types that may run code of the program.
--- Whether it may run code is judged by its callee ([`may_be_inert`]), or by the quiet walk's verdict when the quiet
--- walk ran (`walked`).
local function breaker_of(ctx: Ctx, parts: {Ast.Node}, object: Ast.Exp, held: integer, var: integer, walked: boolean): Ast.Node?
  local node: Ast.Node? = nil
  local waiting: mut {Ast.Node} = {}
  for _, part in ipairs(parts) do
    local found = Writes.length_breaker(part, held, var, waiting, true)
    if found ~= nil and (node == nil or found.first < node.first) then
      node = found
    end
  end
  local first, last = parts[1], parts[#parts]
  if first == nil or last == nil then
    return node
  end
  for _, at in ipairs(Writes.may_reach(ctx, waiting, object, var, base_of(first).first, base_of(last).last)) do
    local runs = false
    if (at.kind == "ForIn") or (at.kind == "Local") then
      runs = true
    elseif (at.kind == "Call") and not (Tests.quiet_callee(at.callee) or Tests.inert_callee(at.callee)) then
      runs = true
    elseif walked and (at.kind == "Binary") then
      runs = ctx.runs[at.id] == true
    elseif walked then
      runs = ctx.inert[at.id] ~= true
    end
    if runs and (node == nil or at.first < node.first) then
      node = at
    end
  end
  return node
end

--- Returns what stopped the numeric loop `s` from counting the keys of a local `t`, when `s` has that form: the
--- earliest code in its body that may change `t` or assign the index ([`breaker_of`]). Returns nil for a loop of
--- another form.
local function lost_of(ctx: Ctx, s: Ast.ForNum, walked: boolean): Lost?
  local object = Writes.counted_array(s)
  local held = if object ~= nil and (object.kind == "Name") then object.binding else nil end
  if object == nil or held == nil then
    return nil
  end
  local node = breaker_of(ctx, { s.body }, object, held, s.var.id, walked)
  if node == nil then
    return nil
  end
  return { var = s.var.id, object = object, node = node }
end

--- For each range test in `arm`'s condition ([`Writes.range_tests`]) that `ranges` does not hold, returns what
--- stopped it from proving the keys of its array: the earliest code in the condition or the block that may change
--- that array ([`breaker_of`]).
function Loops.lost_ranges_of(ctx: Ctx, arm: Ast.Arm, ranges: {Range}, walked: boolean): {Lost}
  local out: mut {Lost} = {}
  for _, test in ipairs(Writes.range_tests(arm.cond)) do
    local object = peel(test.object)
    local held = if object.kind == "Name" then object.binding else nil end
    local proved = false
    for _, range in ipairs(ranges) do
      if range.var == test.var and Writes.same_place(range.object, test.object) then
        proved = true
      end
    end
    local node = if held ~= nil and not proved then breaker_of(ctx, { arm.cond, arm.body }, test.object, held, test.var, walked) else nil end
    if node ~= nil then
      out[#out + 1] = { var = test.var, object = test.object, node = node, ranged = true }
    end
  end
  return out
end

local function numeric_bound(ctx: Ctx, e: Ast.Exp, what: string): integer
  local t = Expressions.expr(ctx, e, nil)
  return Operands.arithmetic_operand(ctx, e, t, "for " .. what)
end

--- Reports the loop `s` when what is written shows it cannot count:
--- - a step of 0, where Lua raises,
--- - a literal start past a literal limit, or
--- - a length counted up to 1 or less (`for i = #xs, 1 do`), or 1 counted down to a length, which runs its body only
---   for a list of one item or none.
local function loop_counts(ctx: Ctx, s: Ast.ForNum)
  local function number_of(e: Ast.Exp?): number?
    if e == nil then return nil end
    local at = peel(e)
    if at.kind == "Unary" and at.op == "-" then
      local by = number_of(at.operand)
      return if by ~= nil then -by else nil end
    end
    return if at.kind == "Integer" or at.kind == "Float" then at.value else nil end
  end
  local function counts_length(e: Ast.Exp): boolean
    local at = peel(e)
    return at.kind == "Unary" and at.op == "#"
  end
  local step_node = s.step
  local step = if step_node == nil then 1 else number_of(step_node) end
  if step == nil then return end
  if step_node ~= nil and step == 0 then
    report(ctx, "loop_never_counts", step_node, "the step of this `for` is 0, and Lua raises \"'for' step is zero\"",
      "write the step the loop counts by, or leave it out to count by 1", {})
    return
  end
  local from, to = number_of(s.from), number_of(s.to)
  local up = step > 0
  local start, limit = text_of(ctx, s.from), text_of(ctx, s.to)
  -- A length is 0 or more, so it never counts up to less.
  local never = (from ~= nil and to ~= nil and (if up then from > to else from < to end)) or
    (up and counts_length(s.from) and to ~= nil and to < 0)
  local down = up and counts_length(s.from) and to ~= nil and to <= 1
  local rising = not up and from == 1 and counts_length(s.to)
  if not (never or down or rising) then return end
  local name = s.var.name
  -- The same step the other way; a step of 1 is left out.
  local by = if step == -1 then "" elseif up then ", -" .. tostring(step) else ", " .. tostring(-step) end
  local other = "to count " .. (if up then "down" else "up" end) .. " write `for " .. name .. " = " .. start .. ", " .. limit .. by .. " do`"
  report(ctx, "loop_never_counts", s.from, "this `for` counts " .. (if up then "up" else "down" end) .. " from " ..
      quoted(start) .. " to " .. quoted(limit) .. ", so its body " .. (if never then "never runs" else
        "runs only where " .. quoted(if down then start else limit end) .. " is at most " .. (if down then limit else start end) end),
    other .. (if never then "" else ", or test the length with an `if`" end), {})
end

function Loops.for_numeric(ctx: Ctx, s: Ast.ForNum)
  local from = numeric_bound(ctx, s.from, "start")
  local _ = numeric_bound(ctx, s.to, "limit")
  local step_node = s.step
  local step = 1
  if step_node ~= nil then
    step = numeric_bound(ctx, step_node, "step")
  end
  loop_counts(ctx, s)
  ctx.vars[s.var.id] = if from == 1 and step == 1 then ctx.store.integer else ctx.store.number end
  if Writes.counts_up(s) then
    ctx.positive[s.var.id] = true
  end
  local entry = ctx.flow
  -- The calls of the limit and the body, whose arguments say whether they run code of the program
  -- ([`Writes.keeps_length`]).
  local waiting: mut {Ast.Node} = {}
  local span = Writes.span_of(s, waiting)
  local pending = if span ~= nil then Writes.may_reach(ctx, waiting, span.object, s.var.id, s.first, s.last) else waiting end
  local grow: Grow? = nil
  if Writes.counts_from_one(s) then
    grow = Writes.grow_in(ctx, s, s.var, s.body)
  end
  local lost: Lost? = nil
  local walked = false
  local function walk(head: Flow.State): Flow.State, Flow.State
    ctx.flow = head
    local loop = open_loop(ctx, grow, span, lost)
    Locals.declare_local(ctx, s.var.id, false)
    ctx.walk.block(ctx, s.body)
    local back, breaks = close_loop(ctx, loop, ctx.flow)
    return back, merge_maybe(ctx, head, breaks)
  end
  if #pending > 0 and span ~= nil then
    -- The loop holds its keys if no call in it that may reach the array ([`Writes.may_reach`]) runs code of the
    -- program. A quiet run of the loop with the keys held types the arguments of each call. If each call is inert,
    -- nothing ran to shorten the array before it, so the reads before it were elements; by induction over the passes,
    -- every read is an element. The reporting run starts from the same state and walks the same way, so its calls are
    -- the same. Inside another quiet run, the proof is taken on trust. The calls typed under both proofs are among
    -- the calls the outer run tests, and the reporting walk after it tests this loop with the outer proof held.
    local inert = Loops.may_be_inert(pending)
    if inert and ctx.proving == 0 then
      ctx.proving = ctx.proving + 1
      Unfilled.quietly(ctx, function()
        local _ = run_loop(ctx, entry, walk)
      end)
      ctx.proving = ctx.proving - 1
      walked = true
      inert = Loops.all_inert(ctx, pending)
    end
    if not inert then
      span = nil
    end
  end
  if span == nil then
    lost = lost_of(ctx, s, walked)
  end
  ctx.flow = run_loop(ctx, entry, walk)
end

--- Checks the values a `for` passes to its iterator (beyond those the loop names) against the iterator's parameters.
--- Lua calls the iterator with the state and control value, which are the second and third values in `given` or nil
--- where the loop names none. Lua then passes the first value of each pass, of type `first`, back as the next control
--- value. `own` is true when the iterator is a local function whose parameters the program can change.
local function passed_back(ctx: Ctx, at: Ast.Node, iterator: Fn, given: {Type}, first: Type?, own: boolean)
  for place, role in ipairs({ "state", "first control value" }) do
    local param = iterator.params[place]
    local wanted = if param ~= nil then param.type else iterator.rest end
    if wanted == nil or wanted.tag == "any" or Context.names_invalid(wanted) then
      continue
    end
    local named = given[place + 1]
    if named == nil and not below(ctx, ctx.nil_type, wanted) then
      report(ctx, "arity", at, "the iterator takes " .. tq(ctx, wanted) .. " as its " .. (if place == 1 then "first" else "second" end) ..
          " argument, and this `for` names no " .. role .. ", so it gets nil",
        "name it after the iterator (`for x in iterator, state, control do`)" ..
          (if own then ", or declare the parameter optional" else "" end), { show(ctx, wanted) })
      return
    elseif place == 2 and first ~= nil and first.tag ~= "invalid" and not below(ctx, first, wanted) and
        (named == nil or below(ctx, named, wanted)) then
      -- The first pass gives it the value that the loop names, or nil.
      local takes = ctx.store:union({ named or ctx.nil_type, first })
      report(ctx, "not_assignable", at, "the iterator returns " .. tq(ctx, first) .. " first, which a `for` passes back to it as " ..
          "its second argument, and it takes " .. tq(ctx, wanted) .. " there",
        (if own then "declare its second parameter " .. tq(ctx, takes) .. ", or loop" else "loop" end) ..
          " over a function of your own that takes nothing and calls it", { show(ctx, first), show(ctx, wanted) })
    end
  end
end

--- Reports the loop `s` over the array `list` itself, which is not an iterator function: Lua would call it. With one
--- name, `cosmic fix` writes the loop over `ipairs`, with an index that hides no name the body reads. `several` says
--- that the expression returns more values than the list, which parentheses cut.
local function for_list(ctx: Ctx, s: Ast.ForIn, list: Ast.Exp, t: Type, several: boolean)
  local value = s.vars[1]
  if value == nil then
    return
  end
  local read: mut {string: boolean} = {}
  Ast.walk(s.body, function(node: Ast.Node): boolean
    if node.kind == "Name" then
      read[node.text] = true
    end
    return true
  end)
  local index = "_"
  while read[index] == true do
    index = index .. "i"
  end
  local names = if #s.vars == 1 then index .. ", " .. value.name else value.name .. ", " .. (s.vars[2] or value).name end
  local rewrite: Codes.Rewrite? = nil
  local kept = #s.vars > 1
  for i = value.first + 1, base_of(list).last do
    kept = kept or ctx.tokens.comments[i] ~= nil
  end
  local function given(text: string): string
    return "ipairs(" .. (if several then "(" .. text .. ")" else text end) .. ")"
  end
  if not kept then
    local from = Lexer.offset(ctx.tokens, value.first)
    rewrite = { before = "", after = "", text = names .. " in " .. given(Context.full_text(ctx, list)), place = {
      y = Lexer.y(ctx.tokens, value.first), x = Lexer.x(ctx.tokens, value.first), offset = from,
      length = Lexer.stop(ctx.tokens, base_of(list).last) - from,
    } }
  end
  report(ctx, "list_loop", list, subject(ctx, list) .. " is " .. tq(ctx, t) .. ", and a `for` calls what follows `in`, " ..
      "which is no function here", "write `for " .. names .. " in " .. given(text_of(ctx, list)) .. " do`" ..
      (if rewrite ~= nil then ", as `cosmic fix` does" else "" end), { show(ctx, t) }, nil, rewrite)
end

function Loops.for_generic(ctx: Ctx, s: Ast.ForIn)
  local store = ctx.store
  Calls.for_rows(ctx, s)
  local vals = values_of(ctx, s.iterators, nil, nil)
  local iterator = vals.types[1] or vals.tail
  local types: mut {Type} = {}
  local fourth = s.iterators[4]
  if fourth ~= nil then
    report(ctx, "iterator_extra", fourth, "a generic `for` takes an iterator, a state and a first control value, and " ..
        subject(ctx, fourth) .. " is a fourth: Lua takes it as the value to close, and raises when it has no `__close`",
      "write at most three expressions after `in`")
  else
    -- A call in the last place that returns a fourth value gives the same closing value.
    local closing = vals.types[4]
    local last_expression = s.iterators[#s.iterators]
    local tail = vals.tail
    if closing ~= nil and closing ~= ctx.nil_type and last_expression ~= nil then
      report(ctx, "iterator_extra", last_expression, subject(ctx, last_expression) .. " returns a fourth value, which Lua takes " ..
          "as the value to close, and raises when it has no `__close`", "write at most three expressions after `in`")
    elseif closing == nil and tail ~= nil and tail ~= ctx.nil_type and tail.tag ~= "invalid" and last_expression ~= nil then
      -- The values after the third are not counted: any number may follow, and the fourth is the value to close.
      report(ctx, "iterator_extra", last_expression, subject(ctx, last_expression) .. " returns any number of " ..
          tq(ctx, tail) .. " values after those it lists, and Lua takes a fourth as the value to close, raising when it has " ..
          "no `__close`", "name the three values first (`local iterator, state, control = ...`) and write `for x in " ..
          "iterator, state, control do`, or return exactly an iterator, a state and a control value")
    end
  end
  local several, last = vals.lists, vals.last
  if several ~= nil and last ~= nil then
    local _ = first_value(ctx, last, several)
  elseif iterator == nil then
    local first = s.iterators[1]!
    report(ctx, "no_value", first, subject(ctx, first) .. " returns nothing, so there is no iterator to loop over",
      "iterate with `ipairs(...)`, `pairs(...)` or an iterator function")
  end
  local before = #ctx.errors
  local generic_iterator: Fn? = nil
  local solved: Instance? = nil
  local stepped, over = s.iterators[1], vals.types[2]
  local by_next = if stepped ~= nil then peel(stepped) else nil end
  if by_next ~= nil and by_next.kind == "Name" and by_next.binding == nil and by_next.text == "next" and over ~= nil then
    local walked = s.iterators[2] or by_next
    local walking = ctx.store:non_nil(over)
    local list = walking.tag == "array" or (walking.tag == "named" and Calls.hooks(ctx).array_part(walking) ~= nil)
    if list or walking.tag == "named" or Context.is_text(walking) then
      report(ctx, if walking.tag == "named" and not Context.is_text(walking) then "record_as_map" else "not_assignable" end, walked, subject(ctx, walked) .. " is " ..
          tq(ctx, over) .. ", and `next` walks a map",
        (if nilable(over) then "test it for nil first, and " else "" end) .. if list then "walk an array with `for i, v in ipairs(" .. text_of(ctx, walked) .. ") do`" ..
            (if walking.tag == "named" then ", and read the named fields by name" else "" end)
          elseif Context.is_text(walking) then "give `next` a map"
          else "read its fields by name, or keep the values in a map `{string: T}`" end, { show(ctx, over) })
      iterator = ctx.invalid
    end
  end
  if iterator ~= nil and (iterator.tag == "fn") and #iterator.tparams > 0 then
    -- An iterator that is a generic function is called with the state and the control value.
    local known: mut {integer: Type} = {}
    for i = 1, 2 do
      local value = vals.types[i + 1]
      if value ~= nil then
        known[i] = value
      end
    end
    local given: Prepared = { known = known, pending = {}, count = math.max(0, math.min(2, #vals.types - 1)), open = false }
    before = #ctx.errors
    generic_iterator = iterator
    solved = Calls.solve(ctx, s.iterators[1]!, text_of(ctx, s.iterators[1]!), iterator, s.iterators, given, 0, nil, nil, true)
    local made = solved.fn
    if made ~= nil then
      iterator = made
    end
  end
  if iterator ~= nil and iterator.tag == "array" and #s.iterators == 1 then
    for_list(ctx, s, s.iterators[1], iterator, vals.types[2] ~= nil or vals.tail ~= nil)
    -- One name is taken as the value, and two as the index and the value.
    for i = 1, #s.vars do
      types[#types + 1] = if i == #s.vars then iterator.element elseif i == 1 then store.integer else ctx.invalid end
    end
  elseif iterator == nil or iterator.tag == "invalid" then
    for i = 1, #s.vars do
      types[i] = ctx.invalid
    end
  elseif (iterator.tag == "fn") and #iterator.tparams > 0 then
    for i = 1, #s.vars do
      types[i] = ctx.invalid
    end
  elseif (iterator.tag == "fn") then
    local alts: mut {Alt} = {}
    for _, alt in ipairs(iterator.rets) do
      local first = alt.items[1]
      if not (first ~= nil and first.tag == "nil") then
        alts[#alts + 1] = alt
      end
    end
    local produces, open = 0, false
    for _, alt in ipairs(alts) do
      produces = math.max(produces, #alt.items)
      open = open or alt.tail ~= nil
    end
    local surplus = s.vars[produces + 1]
    if surplus ~= nil and not open and #alts > 0 then
      report(ctx, "iterator_variables", surplus, quoted(surplus.name) .. " is variable " .. tostring(produces + 1) ..
          " of a `for`, and the iterator returns " .. tostring(produces) .. (if produces == 1 then " value" else " values" end) ..
          ", so it is always nil",
        "name no more variables than the iterator returns values")
    end
    for i = 1, #s.vars do
      local t = column(ctx, alts, i)
      if i == 1 then
        t = store:non_nil(t)
      end
      types[i] = t
    end
    local told = #ctx.errors
    for place, role in ipairs({ "state", "first value" }) do
      local given, param = vals.types[place + 1], iterator.params[place]
      local wanted = if param ~= nil then param.type else iterator.rest end
      local at = s.iterators[math.min(place + 1, #s.iterators)]
      if given ~= nil and at ~= nil then
        if wanted ~= nil then
          ctx.wanted_by = if stepped ~= nil then Expressions.declared_by(ctx, stepped) else "" end
          local _ = expect_argument(ctx, at, given, wanted, " as the " .. role .. " of the iterator")
          ctx.wanted_by = ""
        elseif given.tag ~= "nil" and given.tag ~= "invalid" then
          -- A `function()` may be one with an optional parameter of any type, which the value would fill.
          report(ctx, "arity", at, "the iterator takes no " .. role .. ", but the `for` gives it " .. tq(ctx, given),
            "leave it out, or declare the parameter that the iterator takes it in")
        end
      end
    end
    local only = iterator.params[1]
    local source = if stepped ~= nil then peel(stepped) else nil end
    local named = if source ~= nil and source.kind == "Name" then source.binding else nil end
    local shows = named ~= nil and ctx.written_functions[named] == true
    if #ctx.errors == told and stepped ~= nil and types[1] ~= nil and #iterator.params == 1 and only ~= nil and iterator.rest == nil and
        not below(ctx, ctx.nil_type, only.type) and only.omittable ~= true and not shows and not Refusals.knows_parameters(ctx, stepped) then
      report(ctx, "arity", stepped, "the iterator shows one parameter, and a `for` passes each value back to it as a second " ..
          "argument, which an optional parameter that its type leaves out would take",
        "loop over a function of your own that takes nothing and calls it")
    end
    if stepped ~= nil and vals.tail == nil then
      local at = peel(stepped)
      local bound = if at.kind == "Name" then at.binding else nil end
      local held = if bound ~= nil then ctx.scoped.vars[bound] else nil end
      passed_back(ctx, stepped, iterator, vals.types, types[1], held ~= nil and held.kind == "function")
    end
  else
    report(ctx, "not_callable", s.iterators[1]!, subject(ctx, s.iterators[1]!) .. " is " .. tq(ctx, iterator) ..
        ", which is no iterator function",
      "iterate a list with `ipairs(...)`, a map with `pairs(...)`, or pass an iterator function", { show(ctx, iterator) })
    for i = 1, #s.vars do
      types[i] = ctx.invalid
    end
  end
  if solved ~= nil and generic_iterator ~= nil then
    Calls.holes(ctx, s.iterators[1]!, text_of(ctx, s.iterators[1]!), generic_iterator, solved, before)
  end
  for i, v in ipairs(s.vars) do
    ctx.vars[v.id] = types[i] or ctx.invalid
  end
  local entry = ctx.flow
  local grow: Grow? = nil
  local index = s.vars[1]
  if index ~= nil and Writes.counts_ipairs(ctx, s) then
    grow = Writes.grow_in(ctx, s, index, s.body)
    ctx.positive[index.id] = true
  end
  ctx.flow = run_loop(ctx, entry, function(head: Flow.State): Flow.State, Flow.State
    -- The iterator runs before each pass and when the loop ends, and may shorten an array.
    local ran = Flow.forget_lengths(head)
    ctx.flow = ran
    local loop = open_loop(ctx, grow)
    for _, v in ipairs(s.vars) do
      Locals.declare_local(ctx, v.id, false)
    end
    ctx.walk.block(ctx, s.body)
    local back, breaks = close_loop(ctx, loop, ctx.flow)
    return back, merge_maybe(ctx, ran, breaks)
  end)
  -- The value to close, which the iterator call may return in the fourth place, is closed where the loop ends.
  ctx.flow = Flow.forget_lengths(ctx.flow)
end

--- `while`: the condition is evaluated at the head, the body under the state where it holds, and the loop is left where
--- it does not hold or at a `break`.
function Loops.while_statement(ctx: Ctx, s: Ast.While)
  ctx.flow = run_loop(ctx, ctx.flow, function(head: Flow.State): Flow.State, Flow.State
    ctx.flow = head
    local _ = condition(ctx, s.cond)
    local yes, no = Expressions.edges(ctx, ctx.flow, s.cond)
    ctx.flow = yes
    local loop = open_loop(ctx)
    ctx.walk.block(ctx, s.body)
    local back, breaks = close_loop(ctx, loop, ctx.flow)
    return back, merge_maybe(ctx, no, breaks)
  end)
end

--- `repeat ... until c`: the body runs once before `c`, which sees the locals of the body and the `continue`s. The
--- loop is left where `c` holds or at a `break`, and goes back where `c` does not hold.
function Loops.repeat_statement(ctx: Ctx, s: Ast.Repeat)
  ctx.flow = run_loop(ctx, ctx.flow, function(head: Flow.State): Flow.State, Flow.State
    ctx.flow = head
    local loop = open_loop(ctx)
    loop.scoped = true
    local closers = ctx.closers
    ctx.walk.stats(ctx, s.body)
    local continues = loop.continues
    if continues ~= nil then
      ctx.flow = merge(ctx, ctx.flow, continues)
    end
    local _ = condition(ctx, s.cond)
    local yes, no = Expressions.edges(ctx, ctx.flow, s.cond)
    ctx.loops[#ctx.loops] = nil
    -- The scope of the body ends after the condition, which both edges leave.
    if ctx.closers ~= closers then
      yes, no = Flow.forget_lengths(yes), Flow.forget_lengths(no)
      ctx.closers = closers
    end
    return no, merge_maybe(ctx, yes, loop.breaks)
  end)
end

--- `break` (`leaves`) and `continue`: the state goes to the innermost loop, and the path ends.
function Loops.jump_statement(ctx: Ctx, leaves: boolean)
  local loop = ctx.loops[#ctx.loops]
  if loop ~= nil then
    local f = ctx.flow
    if leaves then
      loop.breaks = merge_maybe(ctx, f, loop.breaks)
    else
      loop.continues = merge_maybe(ctx, f, loop.continues)
    end
  end
  ctx.flow = Flow.dead(ctx.flow)
end

return Loops
