--- The checks of writes to tables: a write that leaves no hole in an array, a read counted by a test, and `table.move`.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Lexer = require("lang.lexer")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local ValueLists = require("lang.check.values")
local type Type = Types.Type
local type Alt = Types.Alt
local type Ctx = Context.Ctx
local type Range = Context.Range
local type Grow = Context.Grow
local type Privacy = Context.Privacy
local type Span = Context.Span
local nilable = Context.nilable
local peel = Ast.peel
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local type Values = ValueLists.Values

--- An index write to a `mut` array that is not an append. Its verdict waits for the statement's values, which show
--- whether the written value is nil.
local record Pending
  target: Ast.Index
  --- Its place among the targets of the statement.
  at: integer
  owner: string
  base: Type
  --- The write is to a view: its `view_written` waits for the values, which tell whether the write may leave a hole.
  view: boolean
  --- The key is an integer, so a key in the range `1` to `#t` is a key of the array ([`Writes.ranges_of`]).
  integral: boolean
end

--- A bound that a comparison sets on a local integer ([`Writes.bound`]).
local record Bound
  --- The id of the binding of the local bounded.
  var: integer
  --- The local `t` of an upper bound `#t`, or nil for a lower bound of 1.
  array?: Ast.Exp
end

--- The rules by which an index write to an array, `mut` or a view, is no hole ([`Writes.leaves_no_hole`]).
local record Writes
  type Pending = Pending
  type Bound = Bound
end

--- Whether `a` and `b` name the same place: a name, or fields of one. A global is one place, since no program assigns it.
function Writes.same_place(a: Ast.Exp, b: Ast.Exp): boolean
  local x, y = peel(a), peel(b)
  if (x.kind == "Name") and (y.kind == "Name") then
    return x.binding == y.binding and (x.binding ~= nil or x.text == y.text)
  elseif (x.kind == "Field") and (y.kind == "Field") then
    return x.name == y.name and Writes.same_place(x.object, y.object)
  end
  return false
end

--- Whether `key` is `#object`: the key of the last element of the array `object`.
function Writes.is_length_of(key: Ast.Exp, object: Ast.Exp): boolean
  local len = peel(key)
  return (len.kind == "Unary") and len.op == "#" and Writes.same_place(len.operand, object)
end

--- Whether `e` is `#place` for `array`, or `#array - k` for a literal `k` of 0 or more: at most the length of the array.
function Writes.at_most_length(e: Ast.Exp, array: Ast.Exp): boolean
  local x = peel(e)
  if (x.kind == "Binary") and x.op == "-" then
    local k = peel(x.right)
    return (k.kind == "Integer") and k.value >= 0 and Writes.is_length_of(x.left, array)
  end
  return Writes.is_length_of(e, array)
end

--- Whether `e` is a name, or a field of one.
function Writes.is_place(e: Ast.Exp): boolean
  local x = peel(e)
  if (x.kind == "Name") then
    return true
  end
  return (x.kind == "Field") and Writes.is_place(x.object)
end

--- Returns whether the call `table.move(a1, f, e, t [, a2])` keeps the array it writes dense and copies only elements
--- that are there. `a1` and `a2` are arrays with elements 1 to their length and no nils, so the copy:
---   - reads elements `f` to `e` of `a1`, which are all present when `f` is a literal of 1 or more and `e` is at most
---     `#a1` (the range is empty when `e` is below `f`), and
---   - writes them at `t` onward, a contiguous run that leaves no gap when `t` is 1 (starting the array, with
---     elements past the run unchanged) or `#a2 + 1` (continuing the array).
---
--- Every argument is a literal, a place, or the length of a place, so nothing runs between reading the lengths and
--- the copy to change them. `a2` may be a table literal when `t` is 1. A `t` of 0 or less writes keys no array has,
--- and a `t` above `#a2 + 1` leaves a hole, so neither is allowed.
function Writes.move_dense(args: {Ast.Exp}): boolean
  local a1, f, e, t, a2 = args[1], args[2], args[3], args[4], args[5]
  if a1 == nil or f == nil or e == nil or t == nil or #args > 5 or not Writes.is_place(a1) then
    return false
  end
  local from = peel(f)
  if not ((from.kind == "Integer") and from.value >= 1) or not Writes.at_most_length(e, a1) then
    return false
  end
  local to = peel(t)
  if (to.kind == "Integer") and to.value == 1 then
    return a2 == nil or Writes.is_place(a2) or peel(a2).kind == "Table"
  end
  local into = if a2 == nil then a1 else a2 end
  if not Writes.is_place(into) or not ((to.kind == "Binary") and to.op == "+") then
    return false
  end
  local one = peel(to.right)
  return (one.kind == "Integer") and one.value == 1 and Writes.is_length_of(to.left, into)
end

--- Reports the call `node` of `table.move` that [`Writes.move_dense`] does not accept.
function Writes.move_refuse(ctx: Ctx, node: Ast.Call)
  report(ctx, "array_hole", node, "`table.move` here may copy a nil or leave a hole in the array it writes",
    "copy elements that are there (`table.move(a, 1, #a, 1, b)`, the first element being a literal 1 or more and the last " ..
      "`#a`) and write them at 1 or at `#b + 1`; or append with `b[#b + 1] = v` or `table.insert`")
end

--- Reports reads of `table.move` that are not calls: a function value called later has no arguments to check.
function Writes.move_stray(ctx: Ctx)
  for _, read in pairs(ctx.moves) do
    report(ctx, "array_hole", read, "`table.move` is read as a value, and a call of it is checked only where it is written",
      "call it where you name it: `table.move(a, 1, #a, 1, b)`")
  end
end

--- Notes `node` if the read of member `name` on `base` is `table.move` ([`Writes.move_stray`]). Any spelling
--- (`table.move`, `table["move"]`, or another name for the library) matches the declaration of `table`.
function Writes.note_move(ctx: Ctx, node: Ast.Node, base: Type, name: string)
  local library = ctx.program.globals["table"]
  if name == "move" and library ~= nil and (base.tag == "named") and base.decl == library.decl then
    ctx.moves[node.id] = node
  end
end

--- Returns the type at column `i` of `alts`. Each alternative contributes its type at `i`, `T?` if it has a tail, or
--- nil if it lacks that position; the result is their union.
function Writes.column(ctx: Ctx, alts: {Alt}, i: integer): Type
  local types: mut {Type} = {}
  for _, alt in ipairs(alts) do
    local item = alt.items[i]
    local tail = alt.tail
    if item ~= nil then
      types[#types + 1] = item
    elseif tail ~= nil then
      types[#types + 1] = ctx.store:optional(tail)
    else
      types[#types + 1] = ctx.nil_type
    end
  end
  return ctx.store:union(types)
end
local column = Writes.column

--- Returns the type of value `i` in `vals`, or nil if there is none.
function Writes.value_at(ctx: Ctx, vals: Values, i: integer): Type?
  local held = vals.types[i]
  local several, tail = vals.lists, vals.tail
  if held ~= nil then
    return held
  elseif several ~= nil then
    -- The lists belong to the last value, which starts after `vals.types`.
    return column(ctx, several, i - #vals.types)
  elseif tail ~= nil then
    if tail.tag == "invalid" then
      return tail
    end
    return ctx.store:optional(tail)
  end
  return nil
end
local value_at = Writes.value_at

--- Whether the key of `target` is `#object + 1`, which appends.
function Writes.is_append(target: Ast.Index): boolean
  local key = peel(target.key)
  if (key.kind == "Binary") and key.op == "+" then
    local one = key.right
    return Writes.is_length_of(key.left, target.object) and (one.kind == "Integer") and one.value == 1
  end
  return false
end

--- Whether a value of type `t` is known not to be nil. Returns false for an optional, `any`, or a type with no value.
function Writes.present(t: Type): boolean
  local tag = t.tag
  return not nilable(t) and tag ~= "any" and tag ~= "invalid" and tag ~= "never"
end

--- Whether `body` keeps the array held by the local `array` from shrinking below its prior length and never assigns
--- the loop index local `var`. Code that may shorten the array includes a call, a generic `for` iterator (a call of
--- its own), and the `__close` of a `<close>` local. It also includes a write of nil, an assignment to `array`, and a
--- comparison that may call a class's `__lt` or `__le` ([`Writes.plain_compare`]). No other code runs in `body`
--- because no other metamethod can run. `class_metamethod` allows only `__close`, `__tostring` (both reached by the
--- forms above), `__lt`, `__le`, and `__gc`. The VM runs `__gc` only at a non-inert call or `collectgarbage`
--- (patch/lua/19-finalizers-at-calls-gc.txt). `setmetatable_call` refuses `setmetatable`, and `operand_type` refuses
--- any other operator on a record or a class. Revisit the loop rule if any of these three is relaxed;
--- lang/check_test.tl pins them beside the loop tests. [`Writes.length_limit`] also relies on `math.min` taking only
--- `Numeric` values (lang/stdlib.d.tl), so its comparisons call no `__lt`.
---
--- With `pending`, a call that is not [`Writes.scalar_math`] and a comparison that is not [`Writes.plain_compare`] go
--- into `pending` instead of being refused here. Whether they run program code depends on their argument or operand
--- types, which the body walk finds (`ctx.inert` is set where the call is checked, and `ctx.runs` where the
--- comparison is). The same holds for an `ipairs` or `pairs` call in a generic `for` ([`Writes.walks_table`]): when
--- that call is inert, the C iterator it returns runs no program code either. A loop over another iterator and a
--- `<close>` local run program code and wait in `pending` too, because that code may be unable to reach the array
--- ([`Writes.may_reach`]). The caller walks the body quietly with the proof and keeps the proof only if each call in
--- `pending` that may reach the array is inert (`for_numeric` of lang/check/loops.tl, `if_statement` of lang/check/init.tl).
function Writes.scalar_math(call: Ast.Call, var: integer): boolean
  local callee = call.callee
  if not ((callee.kind == "Field") and (callee.object.kind == "Name") and callee.object.binding == nil and callee.object.text == "math") then
    return false
  end
  for _, given in ipairs(call.args) do
    if not Writes.scalar(given, var) then
      return false
    end
  end
  return true
end

--- The comparison that holds when the operands of another are swapped: `k <= i` is `i >= k`.
local TURNED <const>: {string: string} = { ["<="] = ">=", ["<"] = ">", [">="] = "<=", [">"] = "<" }

--- Whether the binary expression `e` runs no program code. This holds if `e` is not `<`, `<=`, `>`, or `>=`, or if
--- one operand is a number or a string (a literal, arithmetic, concatenation, a unary operator, or the loop index
--- local `var`). Then the other operand is too, so no class's `__lt` or `__le` is called.
function Writes.plain_compare(e: Ast.Binary, var: integer): boolean
  if TURNED[e.op] == nil then
    return true
  end
  for _, side in ipairs({ e.left, e.right }) do
    local at = peel(side)
    if at.kind == "Integer" or at.kind == "Float" or at.kind == "String" or (at.kind == "Unary") or
        ((at.kind == "Name") and at.binding == var) or ((at.kind == "Binary") and TURNED[at.op] == nil and at.op ~= "and" and
            at.op ~= "or" and at.op ~= "==" and at.op ~= "~=") then
      return true
    end
  end
  return false
end

function Writes.scalar(e: Ast.Exp, var: integer): boolean
  local at = peel(e)
  if (at.kind == "Name") then
    return at.binding == var
  elseif (at.kind == "Binary") then
    return at.op ~= "and" and at.op ~= "or" and Writes.plain_compare(at, var)
  elseif (at.kind == "Unary") then
    return true
  end
  return at.kind == "Integer" or at.kind == "Float" or at.kind == "String" or at.kind == "Boolean"
end

--- Whether the generic `for` statement `s` loops over a single-argument call to the library `ipairs` or `pairs`. When
--- that call is inert ([`Tests.table_walker`]), each call to the iterator it returns is inert too.
function Writes.walks_table(s: Ast.ForIn): boolean
  local only = s.iterators[1]
  if #s.iterators ~= 1 or only == nil then
    return false
  end
  local call = peel(only)
  if call.kind ~= "Call" or #call.args ~= 1 then
    return false
  end
  local callee = peel(call.callee)
  return callee.kind == "Name" and callee.binding == nil and (callee.text == "ipairs" or callee.text == "pairs")
end

function Writes.keeps_length(body: Ast.Node, array: integer, var: integer, pending?: mut {Ast.Node}): boolean
  return Writes.length_breaker(body, array, var, pending) == nil
end

--- Returns a node in `body` that [`Writes.keeps_length`] finds may change the length of the array held by local
--- `array` or assign `var`, or nil if there is none. Calls and comparisons put in `pending` are not returned here.
--- With `whole`, it scans all of `body` and returns the earliest such node in the source, for the hint on a read the
--- loop could not prove. Without `whole`, it returns the first such node it meets.
function Writes.length_breaker(body: Ast.Node, array: integer, var: integer, pending?: mut {Ast.Node}, whole?: boolean):
    Ast.Node?
  -- A closure cannot assign an outer local, so each breaking node is recorded in a list. Statements wait in a list
  -- too, so a body of any depth is walked without recursion.
  local marks: mut {Ast.Node} = {}
  local waiting: mut {Ast.Node} = { body }
  local function wait(child: Ast.Node)
    waiting[#waiting + 1] = child
  end
  while #waiting > 0 and (whole == true or #marks == 0) do
    local node = assert(waiting[#waiting])
    waiting[#waiting] = nil
    if pending ~= nil and ((node.kind == "Call" and not Writes.scalar_math(node, var)) or (node.kind == "MethodCall") or
        ((node.kind == "Binary") and not Writes.plain_compare(node, var))) then
      -- Whether the call or the comparison runs code of the program is known once its operands are typed.
      pending[#pending + 1] = node
    elseif pending ~= nil and (node.kind == "ForIn") and Writes.walks_table(node) then
      -- Its iterator is a C function that runs no program code when the `ipairs` or `pairs` call is inert. That call
      -- is queued in `pending` as a child of the loop.
    elseif pending ~= nil and (node.kind == "ForIn") then
      pending[#pending + 1] = node
    elseif (node.kind == "Call" and not Writes.scalar_math(node, var)) or (node.kind == "MethodCall") or (node.kind == "ForIn") or
        ((node.kind == "Binary") and not Writes.plain_compare(node, var)) then
      marks[#marks + 1] = node
    elseif (node.kind == "Local") then
      for _, binding in ipairs(node.bindings) do
        if binding.attr == "close" and pending ~= nil then
          pending[#pending + 1] = node
        elseif binding.attr == "close" then
          marks[#marks + 1] = node
        end
      end
    elseif (node.kind == "Assign") then
      -- A target with no value of its own is given nil.
      if #node.values < #node.targets then
        marks[#marks + 1] = node
      end
      for i, target in ipairs(node.targets) do
        local value = node.values[i]
        if (target.kind == "Name") then
          -- `t = {}` replaces the table, and the proof needs a loop index that is never assigned.
          if target.binding == array or target.binding == var then
            marks[#marks + 1] = node
          end
        elseif (target.kind == "Index") then
          local object = peel(target.object)
          if value ~= nil and peel(value).kind == "Nil" then
            -- Any table may be the array under another name.
            marks[#marks + 1] = node
          elseif (object.kind == "Name") and object.binding == array then
            -- The write at the index of the loop overwrites; any other write may append or leave a hole.
            local key = peel(target.key)
            if not ((key.kind == "Name") and key.binding == var) then
              marks[#marks + 1] = node
            end
          end
        end
      end
    end
    Ast.children(node, wait)
  end
  local earliest: Ast.Node? = nil
  for _, mark in ipairs(marks) do
    if earliest == nil or mark.first < earliest.first then
      earliest = mark
    end
  end
  return earliest
end

--- Returns the local `t` and literal `b` when a numeric loop limit `to` (with index `var`) is at most `#t - b`, or
--- nil for another form. Accepts `#t`, `#t - b`, or `math.min` of that form with other arguments that run no program
--- code ([`Writes.keeps_length`] on each). Because those arguments run no code, nothing can change `t` between `#t`
--- and the loop. `math.min` returns the least of its arguments, so the limit is at most `#t - b`.
function Writes.length_limit(to: Ast.Exp, var: integer, pending?: mut {Ast.Node}): (Ast.Exp, integer) | (nil, integer)
  local at = peel(to)
  local slack = 0
  if (at.kind == "Binary") and at.op == "-" then
    local by = peel(at.right)
    if not ((by.kind == "Integer") and by.value >= 0) then
      return nil, 0
    end
    slack = by.value
    at = peel(at.left)
  end
  if (at.kind == "Unary") and at.op == "#" then
    local operand = peel(at.operand)
    if (operand.kind == "Name") then
      return operand, slack
    end
    return nil, 0
  end
  if not ((at.kind == "Call") and slack == 0) then
    return nil, 0
  end
  local callee = peel(at.callee)
  if not ((callee.kind == "Field") and callee.name == "min" and (callee.object.kind == "Name") and
      callee.object.binding == nil and callee.object.text == "math") then
    return nil, 0
  end
  local found: Ast.Exp? = nil
  local inner = 0
  local which = 0
  for i, given in ipairs(at.args) do
    if found == nil and peel(given).kind ~= "Call" then
      local object, short = Writes.length_limit(given, var, pending)
      if object ~= nil then
        found, inner, which = object, short, i
      end
    end
  end
  local held = if found ~= nil and (found.kind == "Name") then found.binding else nil end
  if found == nil or held == nil then
    return nil, 0
  end
  for i, given in ipairs(at.args) do
    if i ~= which and not Writes.keeps_length(given, held, var, pending) then
      return nil, 0
    end
  end
  return found, inner
end

--- Whether the numeric loop `s` counts up from a literal of 1 or more, by a literal of 1 or more or with no step. Its
--- index is then an integer of 1 or more, whatever the limit is.
function Writes.counts_up(s: Ast.ForNum): boolean
  local from = peel(s.from)
  local step = s.step
  if not (from.kind == "Integer" and from.value >= 1) then
    return false
  elseif step == nil then
    return true
  end
  local given = peel(step)
  return given.kind == "Integer" and given.value >= 1
end

--- Returns the integer value of loop step `e` (`2`, `-1`), 1 for no step, or nil for any other expression.
local function step_of(e: Ast.Exp?): integer?
  if e == nil then
    return 1
  end
  local at = peel(e)
  if at.kind == "Unary" and at.op == "-" then
    local by = peel(at.operand)
    return if by.kind == "Integer" then -by.value else nil end
  end
  return if at.kind == "Integer" then at.value else nil end
end

--- Returns the upper bound expression and lower bound literal (1 or more) of numeric loop `s` if it counts keys, or
--- nil otherwise. The loop must count up from the literal to the expression by a literal of 1 or more, or down from
--- the expression to the literal by a literal of -1 or less.
function Writes.key_bounds(s: Ast.ForNum): (Ast.Exp, integer) | (nil, integer)
  local step = step_of(s.step) or 0
  local most, least = s.to, peel(s.from)
  if step < 0 then
    most, least = s.from, peel(s.to)
  end
  if step == 0 or least.kind ~= "Integer" or least.value < 1 then
    return nil, 0
  end
  return most, least.value
end

--- Returns the local `t` whose keys the numeric loop `s` counts based on its header, regardless of its body, or nil
--- for another form. Requires [`Writes.key_bounds`] with an upper bound of at most `#t` ([`Writes.length_limit`]).
--- Used to build the hint naming what in the body stopped the loop from proving a read ([`Writes.length_breaker`]).
function Writes.counted_array(s: Ast.ForNum): Ast.Exp?
  local most, _ = Writes.key_bounds(s)
  if most == nil then
    return nil
  end
  local object, _ = Writes.length_limit(most, s.var.id, nil)
  if object == nil or not (object.kind == "Name") or object.binding == nil then
    return nil
  end
  return object
end

--- Returns the range bound that comparison `e` sets on a local, or nil if `e` is not a range test. Gives a lower
--- bound of 1 for `i >= k` (literal `k` of 1 or more) or `i > k` (literal `k` of 0 or more). Gives an upper bound of
--- `#t` for `i <= #t` or `i < #t`, where `t` is a local. Either operand may come first (`1 <= i`, `#t >= i`).
function Writes.bound(e: Ast.Node): Bound?
  local at = peel(e)
  if at.kind ~= "Binary" then
    return nil
  end
  local op: string = at.op
  local left, right = peel(at.left), peel(at.right)
  -- `k <= i` is `i >= k`: the local goes on the left.
  if right.kind == "Name" and left.kind ~= "Name" then
    left, right, op = right, left, TURNED[op] or ""
  end
  if left.kind ~= "Name" then
    return nil
  end
  local var = left.binding
  if var == nil then
    return nil
  end
  if right.kind == "Integer" then
    if (op == ">=" and right.value >= 1) or (op == ">" and right.value >= 0) then
      return { var = var }
    end
  elseif right.kind == "Unary" and right.op == "#" and (op == "<=" or op == "<") then
    local array = peel(right.operand)
    if array.kind == "Name" and array.binding ~= nil then
      return { var = var, array = array }
    end
  end
  return nil
end

--- Returns the array key ranges that `cond` proves for an `if` arm's `body`. For each local `t` and local `i` bounded
--- from both sides in an `and` chain in `cond` (`i >= 1 and i <= #t`), `i` is a key of `t` throughout `body` if
--- [`Writes.keeps_length`] says neither `cond` nor `body` can change the length of `t`, assign `t`, or assign `i`. A
--- non-nil write at `i` then overwrites an element ([`Writes.leaves_no_hole`], which also requires `i` to be an
--- integer), and a read at `i` is an element ([`Writes.counted_read`], which requires an integer key too).
---
--- Why it holds: `body` runs only when every operand of the `and` chain evaluated to true, so `1 <= i <= #t` held
--- then. Comparing an integer and a length runs no code. [`Writes.keeps_length`] refuses any code that could run
--- after the bounds: a call, an iterator, a `__close`, a write of nil or to another key of `t`, and an assignment to
--- `t` or `i`. So `t` keeps every element it had and `i` keeps its value in `body` and in later operands of the
--- chain. The range applies to `body` alone, so a read in a later operand is still optional. A function created in
--- `body` may run when `t` is shorter, so its body starts with no range ([`Functions.function_body`]).
function Writes.ranges_of(cond: Ast.Exp, body: Ast.Block, pending?: mut {Ast.Node}): {Range}
  local out: mut {Range} = {}
  for _, range in ipairs(Writes.range_tests(cond)) do
    local object = peel(range.object)
    local held = if object.kind == "Name" then object.binding else nil end
    if held ~= nil and Writes.keeps_length(cond, held, range.var, pending) and
        Writes.keeps_length(body, held, range.var, pending) then
      out[#out + 1] = range
    end
  end
  return out
end

--- Returns the range tests written in `cond`, regardless of its block. Each pairs a local `i` bounded below by a
--- literal and above by the length of a local `t` in one `and` chain ([`Writes.bound`]). [`Writes.ranges_of`] keeps
--- the tests whose condition and block preserve the length. For any other test, the hint on an unproven read names
--- what stopped it.
function Writes.range_tests(cond: Ast.Exp): {Range}
  local operands: mut {Ast.Node} = {}
  local waiting: mut {Ast.Exp} = { cond }
  while #waiting > 0 do
    local e = peel(assert(waiting[#waiting]))
    waiting[#waiting] = nil
    if e.kind == "Binary" and e.op == "and" then
      waiting[#waiting + 1] = e.right
      waiting[#waiting + 1] = e.left
    else
      operands[#operands + 1] = e
    end
  end
  local low: mut {integer: boolean} = {}
  local highs: mut {Bound} = {}
  for _, operand in ipairs(operands) do
    local bound = Writes.bound(operand)
    if bound ~= nil and bound.array == nil then
      low[bound.var] = true
    elseif bound ~= nil then
      highs[#highs + 1] = bound
    end
  end
  local out: mut {Range} = {}
  for _, high in ipairs(highs) do
    local array = high.array
    local object = if array ~= nil then peel(array) else nil end
    if array ~= nil and object ~= nil and object.kind == "Name" and object.binding ~= nil and low[high.var] == true then
      out[#out + 1] = { var = high.var, object = array }
    end
  end
  return out
end

--- Returns the key span that numeric loop `s` proves around its index when it counts keys of an array, or nil
--- otherwise. The loop must have the form `for i = a, #t - b do` (literal step of 1 or more, or omitted) or
--- `for i = #t - b, a, -1 do` (literal step of -1 or less) ([`Writes.key_bounds`]). Here `a` is a literal of 1 or
--- more, `b` is a literal of 0 or more, and the upper bound may be `math.min(n, #t - b)` ([`Writes.length_limit`]).
--- [`Writes.keeps_length`] must also confirm that the body cannot shorten `t`, assign `t`, or assign `i`. The bounds
--- are computed once before the first pass, so `a <= i <= #t - b` holds for the length `t` had then, and `t` has at
--- least as many elements on each pass.
function Writes.span_of(s: Ast.ForNum, pending?: mut {Ast.Node}): Span?
  local most, least = Writes.key_bounds(s)
  if most == nil then
    return nil
  end
  local object, slack = Writes.length_limit(most, s.var.id, pending)
  if object == nil or not (object.kind == "Name") then
    return nil
  end
  local held = object.binding
  if held == nil or not Writes.keeps_length(s.body, held, s.var.id, pending) then
    return nil
  end
  return { var = s.var.id, object = object, from = least, slack = slack }
end

--- Whether `node`, a read of an array at an integer key, reads an element the array has, by one of two proofs. The read
--- is then the element type, not an optional.
---
--- A counted loop ([`Writes.span_of`]): the key is `i`, `i + c` or `i - c`, with `i` the index of a loop `for i = a,
--- #t - b do`, or of one that counts down, over the local `t` the read names and `c` a literal, where the offset
--- (`c` or `-c`) keeps the key inside the array: `a` plus the offset is 1 or more, and the offset is at most `b`. The
--- index is an integer from `a` to `#t - b`, using `#t` from when the loop began. Because `t` keeps every key it had
--- then through each pass, the key is from 1 to `#t`. In `for i = 2, #t - 1 do` the reads `t[i - 1]`, `t[i]` and
--- `t[i + 1]` are all elements.
---
--- A range test ([`Writes.ranges_of`]): the key is a local `i`, and the read is in the block of an `if` whose
--- condition holds `i >= 1 and i <= #t` for the local `t` that the read names. The proof needs a condition and a
--- block that cannot change the length of `t`, assign `t` or assign `i`.
---
--- A function made in the body or block starts with no enclosing loop or range ([`Functions.function_body`]). A read
--- inside it may run when `t` is shorter, so it stays optional. The proof holds for a program the checker accepts.
--- Writing a value that may be nil into `t` is an error at that statement, and a checked run
--- (`cosmic test --check-types`) tests the read.
---
--- A body may do any of these ([`Writes.keeps_length`] with `pending`):
--- - call standard library functions that run no program code, given plain values (`print`, `tostring`, `string.*`,
---   string methods and the rest of [`Tests.inert_callee`]),
--- - loop over `ipairs` or `pairs` of an array or map and append with `table.insert` ([`Tests.table_walker`]),
--- - compare numbers or strings.
---
--- When only the function's own code can name the array ([`Writes.unreachable`]), the body may run any code that is
--- not given the array ([`Writes.may_reach`]). If other code may name the array, a read stays `T?` past such a call,
--- whatever the callee does. What each function changes is not tracked.
function Writes.counted_read(ctx: Ctx, node: Ast.Index): boolean
  return Writes.counted_key(ctx, node.object, node.key)
end

--- Whether the key `at` is one that the array `object` has, by one of the proofs of [`Writes.counted_read`].
function Writes.counted_key(ctx: Ctx, object: Ast.Exp, at: Ast.Exp): boolean
  local key = peel(at)
  local name = key
  local offset = 0
  if (key.kind == "Binary") and (key.op == "+" or key.op == "-") then
    local by = peel(key.right)
    if not ((by.kind == "Integer") and by.value >= 0) then
      return false
    end
    offset = if key.op == "+" then by.value else -by.value end
    name = peel(key.left)
  end
  if name.kind ~= "Name" or name.binding == nil then
    return false
  end
  for _, loop in ipairs(ctx.loops) do
    local span = loop.span
    -- `from > -offset` is `from + offset >= 1`, for a sum that may not fit.
    if span ~= nil and name.binding == span.var and span.from > -offset and offset <= span.slack and
        Writes.same_place(span.object, object) then
      return true
    end
  end
  if offset ~= 0 then
    return false
  end
  for _, range in ipairs(ctx.ranges) do
    if name.binding == range.var and Writes.same_place(range.object, object) then
      return true
    end
  end
  return false
end

--- Whether `child`, a name read in `parent`, only indexes the table, takes its length, returns it or passes it to a
--- standard library function that does not keep it. When true, only the local holds the table.
function Writes.stays_private(ctx: Ctx, parent: Ast.Node, child: Ast.Node): boolean
  if parent.kind == "Index" then
    return parent.object == child
  elseif parent.kind == "Unary" then
    return parent.op == "#"
  elseif parent.kind == "Return" then
    return true
  elseif parent.kind ~= "Call" or parent.args[1] ~= child then
    return false
  end
  local callee = peel(parent.callee)
  local resolved = ctx.scoped.resolved
  if callee.kind == "Name" then
    return resolved[callee.id] == nil and (callee.text == "ipairs" or callee.text == "pairs")
  elseif callee.kind == "Field" then
    local library = peel(callee.object)
    local name = callee.name
    return library.kind == "Name" and library.text == "table" and resolved[library.id] == nil and
      (name == "insert" or name == "remove" or name == "concat" or name == "unpack" or name == "sort")
  end
  return false
end

--- Whether the name `child` of the node `parent` is assigned there, not read.
local function is_target(parent: Ast.Node, child: Ast.Name): boolean
  if parent.kind == "Assign" then
    for _, target in ipairs(parent.targets) do
      if target == child then
        return true
      end
    end
  end
  return false
end

--- What the program does with each local holding a table literal ([`Privacy`]), and where it reads other locals.
--- Computed on the first call.
function Writes.privacy(ctx: Ctx): Privacy
  local held = ctx.privacy
  if held ~= nil then
    return held
  end
  local made: Privacy = { literal = {}, empty = {}, escapes = {}, loops = {}, last_reads = {} }
  local waiting: mut {Ast.Node} = { ctx.input.chunk }
  -- One visit function for the whole walk, given the children of the node in `parent`: a closure for each node was
  -- most of the walk's own time.
  local parent: Ast.Node = ctx.input.chunk
  local function visit(child: Ast.Node)
    if child.kind == "Name" then
      local id = child.binding
      if id ~= nil and not Writes.stays_private(ctx, parent, child) then
        local list: mut {integer} = made.escapes[id] or {}
        made.escapes[id] = list
        list[#list + 1] = child.first
      end
      if id ~= nil and child.text:sub(1, 1) == "_" and not is_target(parent, child) then
        made.last_reads[id] = math.max(made.last_reads[id] or 0, child.first)
      end
    end
    waiting[#waiting + 1] = child
  end
  while #waiting > 0 do
    local node = assert(waiting[#waiting])
    waiting[#waiting] = nil
    if node.kind == "Local" then
      for i, binding in ipairs(node.bindings) do
        local value = node.values[i]
        if value ~= nil and binding.attr ~= "close" then
          local made_of = peel(value)
          if made_of.kind == "Table" then
            made.literal[binding.id] = true
            if #made_of.items == 0 then
              made.empty[binding.id] = true
            end
          end
        end
      end
    elseif node.kind == "While" or node.kind == "Repeat" or node.kind == "ForNum" or node.kind == "ForIn" then
      made.loops[#made.loops + 1] = { first = node.first, last = node.last }
    end
    parent = node
    Ast.children(node, visit)
  end
  ctx.privacy = made
  return made
end

--- Whether only its own function can name the table held by local `id` while tokens `first` to `last` run. This holds
--- when `id`:
--- - is declared with a table literal,
--- - is never assigned, and is never read by a nested function,
--- - does not escape ([`Writes.stays_private`]) in a read at or before `last`, or in a loop enclosing `first` to
---   `last` (the next pass would find the table already escaped).
---
--- Code running in that range then has no way to name the table.
function Writes.unreachable(ctx: Ctx, id: integer, first: integer, last: integer): boolean
  local v = ctx.scoped.vars[id]
  local privacy = Writes.privacy(ctx)
  if v == nil or v.kind ~= "local" or v.assigned or #v.captures > 0 or privacy.literal[id] ~= true then
    return false
  end
  -- Expand the token range to cover any enclosing loops inside the local's scope, where an escape still reaches this
  -- range.
  local from, to = first, last
  for _, loop in ipairs(privacy.loops) do
    if loop.first <= first and last <= loop.last and loop.first >= v.from then
      from, to = math.min(from, loop.first), math.max(to, loop.last)
    end
  end
  for _, at in ipairs(privacy.escapes[id] or {}) do
    if at <= last or (at >= from and at <= to) then
      return false
    end
  end
  return true
end

--- Returns the nodes of `pending` ([`Writes.length_breaker`]) that may change the length of `object` or assign its
--- index `var` while tokens `first` to `last` run.
---
--- By default this is all of `pending`. It narrows to only calls passed `object` itself when:
--- - [`Writes.unreachable`] says no other code can name `object` during `first` to `last`,
--- - `var` is not assigned by another function, and
--- - if this function reads `var` from enclosing code, `var` is not assigned after this function is made (a coroutine
---   may wait in the body meanwhile).
---
--- [`Writes.stays_private`] leaves only standard library calls that do not keep a reference to `object`, such as
--- `table.remove(xs)`.
function Writes.may_reach(ctx: Ctx, pending: {Ast.Node}, object: Ast.Exp, var: integer, first: integer, last: integer): {Ast.Node}
  local array = peel(object)
  local id = if array.kind == "Name" then array.binding else nil end
  local index = ctx.scoped.vars[var]
  if #pending == 0 or id == nil or index == nil or index.closure_assigned or ctx.unfixed_now[var] == true or
      not Writes.unreachable(ctx, id, first, last) then
    return pending
  end
  local out: mut {Ast.Node} = {}
  for _, node in ipairs(pending) do
    local given = if node.kind == "Call" then node.args[1] else nil end
    local named = if given ~= nil then peel(given) else nil end
    if named ~= nil and named.kind == "Name" and named.binding == id then
      out[#out + 1] = node
    end
  end
  return out
end

--- Whether the statement `s`, which writes `object[#object + 1]` and runs code, may see `object` shortened between
--- computing the key and writing the element.
---
--- It cannot when `object` is a local that [`Writes.unreachable`] says only its own function can name while `s` runs.
--- A parameter, a local from a call or another name, a field, or a local read by a closure may be named elsewhere,
--- and no call is known not to shorten it.
function Writes.may_shorten(ctx: Ctx, object: Ast.Exp, s: Ast.Assign): boolean
  local array = peel(object)
  local id: integer? = nil
  if array.kind == "Name" then
    id = array.binding
  end
  if id == nil or not Writes.unreachable(ctx, id, s.first, s.last) then
    return true
  end
  -- Code run by the statement that reads the local (`xs[#xs + 1] = table.remove(xs)`, `g(xs)`) can reach and shorten
  -- the table. This holds whatever [`Writes.stays_private`] says of the same read elsewhere.
  local used: mut {boolean} = {}
  local function look(node: Ast.Node)
    if node.kind == "Name" and node.binding == id then
      used[#used + 1] = true
    else
      Ast.children(node, look)
    end
  end
  for _, target in ipairs(s.targets) do
    local held = peel(target)
    local own = false
    if held.kind == "Index" then
      local base = peel(held.object)
      if base.kind == "Name" then
        own = base.binding == id
      end
    end
    if not own then
      look(target)
    end
  end
  for _, value in ipairs(s.values) do
    look(value)
  end
  return #used > 0
end

--- Whether the statement `stat` holds a `continue`, which skips the rest of the pass of the loop that holds it. A `continue`
--- of an inner loop or of a function made in `stat` is counted too: no other statement is read for it.
function Writes.holds_continue(stat: Ast.Node): boolean
  return Ast.any(stat, function(node: Ast.Node): boolean
    return node.kind == "Continue"
  end)
end

--- Whether `body` writes the array held by local `array` at a key other than the loop index `var`, or removes
--- elements with `table.remove`. `table.insert` does not count because it only appends and keeps the existing keys.
---
--- [`Writes.unreachable`] allows only the reads of `array` permitted by [`Writes.stays_private`]: indexing, length,
--- `return`, a loop over a list, `ipairs`, `pairs` and five `table` functions. Of these, only an index write and
--- `table.remove` change the keys `array` has. `table.insert` and `table.sort` leave the existing keys in place.
function Writes.rewrites_array(ctx: Ctx, body: Ast.Node, array: integer, var: integer): boolean
  return Ast.any(body, function(node: Ast.Node): boolean
    if node.kind == "Assign" then
      for _, target in ipairs(node.targets) do
        local held = peel(target)
        if held.kind == "Index" then
          local object = peel(held.object)
          local key = peel(held.key)
          if object.kind == "Name" and object.binding == array and not (key.kind == "Name" and key.binding == var) then
            return true
          end
        end
      end
    elseif node.kind == "Call" then
      local callee = peel(node.callee)
      local first = node.args[1]
      if callee.kind == "Field" and callee.name == "remove" and first ~= nil then
        local library = peel(callee.object)
        local taken = peel(first)
        if library.kind == "Name" and library.text == "table" and ctx.scoped.resolved[library.id] == nil and
            taken.kind == "Name" and taken.binding == array then
          return true
        end
      end
    end
    return false
  end)
end

--- What `loop` knows of the arrays it fills, when its index `var` counts 1, 2, 3 and so on (the caller checks this
--- with [`Writes.counts_from_one`]). An array `a` is filled when:
---   - a body statement before any statement with a `continue` assigns `a[var]`, so every pass that reaches its end
---     writes the current key,
---   - `a` is a local declared before the loop (a local made in the body is a new array each pass), holds an empty
---     table literal, and [`Writes.unreachable`] says only the function's own code can name it while the loop runs
---     (so calls in the loop or the written value cannot shorten it),
---   - nothing in the body writes `a` at another key or removes an element ([`Writes.rewrites_array`]), and
---   - nothing assigns `var`.
---
--- Why a write at `var` leaves no hole. A `mut` array has keys 1 to its length. Before pass `var`, every earlier pass
--- ran to completion (a `break` or `return` exits the loop, and an error raises) and wrote `a[1]` through
--- `a[var - 1]`. Because nothing removed an element, `a` has at least keys 1 to `var - 1`, so the write at `var`
--- either overwrites a key or appends. If `break` exits the loop on pass `k`, `a` has keys 1 to `k - 1`, so it still
--- has keys 1 to its length. A pass cannot skip its write: the write is a direct statement of the body (not in an
--- `if`, inner loop or function), and no earlier statement can `continue`. The written value is not nil
--- ([`Writes.leaves_no_hole`]), so the key exists afterwards. The array may already hold elements before the loop (in
--- a nested loop or after an append), which only gives it more keys.
function Writes.grow_in(ctx: Ctx, loop: Ast.Node, var: Ast.Binding, body: Ast.Block): Grow?
  local v = ctx.scoped.vars[var.id]
  if v == nil or v.assigned then
    return nil
  end
  local arrays: mut {integer: boolean} = {}
  local count = 0
  for _, stat in ipairs(body.stats) do
    if stat.kind == "Assign" then
      for _, target in ipairs(stat.targets) do
        local held = peel(target)
        if held.kind == "Index" then
          local object = peel(held.object)
          local key = peel(held.key)
          local id: integer? = nil
          if object.kind == "Name" then
            id = object.binding
          end
          if id ~= nil and key.kind == "Name" and key.binding == var.id and arrays[id] == nil then
            arrays[id] = true
            count = count + 1
          end
        end
      end
    end
    if Writes.holds_continue(stat) then
      break
    end
  end
  if count == 0 then
    return nil
  end
  local privacy = Writes.privacy(ctx)
  local filled: mut {integer: boolean} = {}
  local live = 0
  for id in pairs(arrays) do
    local declared = ctx.scoped.vars[id]
    -- A local made in the body is a new array in each pass, with no key from the passes before.
    if declared ~= nil and declared.from <= loop.first and privacy.empty[id] == true and
        Writes.unreachable(ctx, id, loop.first, loop.last) and not Writes.rewrites_array(ctx, body, id, var.id) then
      filled[id] = true
      live = live + 1
    end
  end
  if live == 0 then
    return nil
  end
  return { var = var.id, arrays = filled }
end

--- Whether the numeric loop `s` counts 1, 2, 3 and so on: it starts at a literal of 1 and steps by a literal of 1 or by
--- nothing, so the pass `k` has the index `k`. The limit may be any number.
function Writes.counts_from_one(s: Ast.ForNum): boolean
  local from = peel(s.from)
  if not (from.kind == "Integer" and from.value == 1) then
    return false
  end
  local step = s.step
  if step == nil then
    return true
  end
  local given = peel(step)
  return given.kind == "Integer" and given.value == 1
end

--- Whether the generic loop `s` is `for i, v in ipairs(t) do`: `ipairs` of the library, called with one array, returns the
--- keys 1, 2, 3 and so on in turn, whatever the body does to `t`.
function Writes.counts_ipairs(ctx: Ctx, s: Ast.ForIn): boolean
  local only = s.iterators[1]
  if #s.iterators ~= 1 or only == nil or #s.vars < 1 then
    return false
  end
  local call = peel(only)
  if call.kind ~= "Call" or #call.args ~= 1 then
    return false
  end
  local callee = peel(call.callee)
  return callee.kind == "Name" and callee.text == "ipairs" and ctx.scoped.resolved[callee.id] == nil
end

--- Whether the write `p` leaves its target array with no hole, given the statement's values `vals`. An array has
--- elements from 1 to its length, so writing a non-nil value leaves the other elements in place when the key is:
---   - 1, which appends when the array is empty or overwrites when it is not,
---   - the index of a loop counting keys of the array ([`Writes.span_of`]), where that element exists,
---   - the index of a loop counting from 1 by 1 that writes the array in every pass ([`Writes.grow_in`]), where all
---     earlier keys exist,
---   - an integer `i` in an `if` block whose condition holds `i >= 1 and i <= #t` ([`Writes.ranges_of`]).
---
--- Writing nil would remove an element from the middle. Writing at the length (`t[#t] = v`) writes at 0 when the
--- array is empty, which is not an array key. [`Tests.overwrites`] handles writes at a key that a test proves exists.
---
--- A write in a function made inside the loop (`saved = function() u[i] = 1 end`) or the block is refused only
--- because a function body does not inherit `ctx.loops` or `ctx.ranges` ([`Functions.function_body`]), which hold the
--- span and range. [`Writes.keeps_length`] does not decide this. Keep the two apart: a closure may run when the array
--- is shorter.
function Writes.leaves_no_hole(ctx: Ctx, vals: Values, p: Pending): boolean
  local written = value_at(ctx, vals, p.at)
  if written == nil or not Writes.present(written) then
    return false
  end
  local target = p.target
  local key = peel(target.key)
  if (key.kind == "Integer") and key.value == 1 then
    return true
  end
  if (key.kind == "Name") then
    local object = peel(target.object)
    local array: integer? = nil
    if object.kind == "Name" then
      array = object.binding
    end
    for _, loop in ipairs(ctx.loops) do
      local span = loop.span
      if span ~= nil and key.binding == span.var and Writes.same_place(span.object, target.object) then
        return true
      end
      local grow = loop.grow
      if grow ~= nil and array ~= nil and key.binding == grow.var and grow.arrays[array] == true then
        return true
      end
    end
    for _, range in ipairs(ctx.ranges) do
      if p.integral and key.binding == range.var and Writes.same_place(range.object, target.object) then
        return true
      end
    end
  end
  return false
end

--- Returns whether the assignment `s` calls a function between computing the key of its targets and writing them. Lua
--- computes every target's table and key first, then the values. A call in a value (or in another target's key) may
--- shorten an array after `#t + 1` is computed, so the write lands past the end. A comparison that may call a class's
--- `__lt` or `__le` ([`Writes.plain_compare`]) may do the same. A function literal is not a call, because its body
--- runs elsewhere.
function Writes.runs_code(s: Ast.Assign): boolean
  local calls: mut {boolean} = {}
  local function visit(node: Ast.Node)
    -- No local is known to be a number here: no binding has the id 0.
    if (node.kind == "Call") or (node.kind == "MethodCall") or ((node.kind == "Binary") and not Writes.plain_compare(node, 0)) then
      calls[#calls + 1] = true
    elseif node.kind ~= "FunctionLit" then
      Ast.children(node, visit)
    end
  end
  for _, target in ipairs(s.targets) do
    visit(target)
  end
  for _, value in ipairs(s.values) do
    visit(value)
  end
  return #calls > 0
end

--- Reports an `array_hole` error for an index write that may leave a hole in an array, whether the array is `mut` or
--- a view. A write to a view also triggers `view_written`, so one run reports both. `vals` holds the statement's
--- values. The fix offers a test only where a test would let the write stand: a non-nil value written to a local at
--- an integer local. It offers an element test where `shown` says it shows one ([`Tests.element_shown`]), and
--- otherwise the range test of [`Writes.ranges_of`].
function Writes.report_hole(ctx: Ctx, vals: Values, p: Pending, shown: boolean)
  local target = p.target
  if Writes.is_append(target) then
    report(ctx, "array_hole", target, subject(ctx, target) .. " is written by a statement that calls a function or " ..
        "compares values of a class, which may shorten the array " .. p.owner .. " after the key is computed and leave a hole",
      "take the value first and write after: `local v = <value>`, then `" .. text_of(ctx, target) .. " = v`", { show(ctx, p.base) })
  else
    local t = text_of(ctx, target.object)
    local key, object = peel(target.key), peel(target.object)
    local written = value_at(ctx, vals, p.at)
    local guard = ""
    if key.kind == "Name" and key.binding ~= nil and object.kind == "Name" and object.binding ~= nil and p.integral and
        written ~= nil and Writes.present(written) then
      local i = key.text
      guard = if shown then "overwrite an element inside `if " .. t .. "[" .. i .. "] ~= nil then`, with no call that may shorten `" ..
          t .. "` between the test and the write, " else "overwrite an element inside `if " .. i .. " >= 1 and " .. i .. " <= #" .. t .. " then` (a block that " ..
          "calls no function but `math`'s, writes nil to no table, writes `" .. t .. "` at no other key and assigns " ..
          "neither `" .. i .. "` nor `" .. t .. "`), " end
    end
    report(ctx, "array_hole", target, subject(ctx, target) .. " may leave a hole in the array " .. p.owner,
      "append with `" .. t .. "[#" .. t .. " + 1] = v` or `table.insert`, " .. guard .. "remove with `table.remove`, " ..
        "or key a map `{integer: T}` for sparse data", { show(ctx, p.base) })
  end
end

--- Returns the rewrite for a write to the view `object`: adding `mut ` before its declared type. Applies when
--- `object` is a local in this text declared with an array or map type (`local seen: {string: boolean} = {}`).
--- Returns nil for any other `object`, which needs a choice: a parameter, a field, or a local that takes its type
--- from its value.
function Writes.view_rewrite(ctx: Ctx, object: Ast.Node): Codes.Rewrite?
  local name = peel(object)
  if not (name.kind == "Name") then return nil end
  local binding = name.binding
  if binding == nil then return nil end
  local declared = ctx.annotated[binding]
  if declared == nil or not (declared.kind == "TypeArray" or declared.kind == "TypeMap") then
    return nil
  end
  local place = Lexer.place(ctx.tokens, declared.first)
  return { before = "mut ", after = "", place = { y = place.y, x = place.x, offset = place.offset, length = 0 } }
end

--- Returns the `cause` ([`Codes.Error`]) for fixing writes to the view `object` by declaring it `made`: the binding
--- `object` starts from, how `object` is written from there, and `made`. Returns nil if `object` does not start from
--- a name.
function Writes.view_cause(ctx: Ctx, object: Ast.Node, made: string): string?
  local root = peel(object)
  while root.kind == "Field" or root.kind == "Index" do
    root = peel(root.object)
  end
  if root.kind ~= "Name" or root.binding == nil then return nil end
  return tostring(root.binding) .. ":" .. text_of(ctx, object) .. ":" .. made
end

return Writes
