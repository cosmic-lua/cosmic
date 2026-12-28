--- The types of binary and unary expressions, `if` expressions, and what an `is` test reads.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Flow = require("lang.flow")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local Refusals = require("lang.check.refusals")
local Names = require("lang.check.names")
local Lookup = require("lang.check.members")
local TableLiterals = require("lang.check.table_literals")
local Places = require("lang.check.places")
local Tests = require("lang.check.tests")
local Operands = require("lang.check.operands")
local Narrowing = require("lang.check.narrowing")
local type Type = Types.Type
local type Ctx = Context.Ctx
local peel = Ast.peel
local below = Context.below
local has_enum = Context.has_enum
local is_bool = Context.is_bool
local is_integer_enum = Context.is_integer_enum
local all_text = Context.all_text
local listed = Context.listed
local members_of = Context.members_of
local nilable = Context.nilable
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local full_text = Context.full_text
local tq = Context.tq
local ARITHMETIC = Operands.ARITHMETIC
local BITWISE = Operands.BITWISE
local DIVISION = Operands.DIVISION
local KIND_WORDS = Lookup.KIND_WORDS
local ORDERED = Operands.ORDERED
local condition = Narrowing.condition
local condition_kind = Operands.condition_kind
local expect = Refusals.expect
local join = TableLiterals.join
local merge = Places.merge
local merge_all = Places.merge_all
local string_literal = Names.string_literal
local type_names = TableLiterals.type_names

--- The checks of a binary or unary operator, and of the `is` test and the `if` expression.
local record Operators
end

--- Returns the fix for comparing a non-optional local against nil (`p ~= nil`): declare the local optional where it
--- is created, as with a cursor that runs out (`local p: integer? = 1`). Returns nil for any other test.
function Operators.optional_fix(ctx: Ctx, node: Ast.Binary): string?
  local name, other = peel(node.left), peel(node.right)
  if (name.kind ~= "Name") then name, other = other, name end
  if not (other.kind == "Nil") then return nil end
  local fix = Refusals.optional_local(ctx, name)
  return if fix ~= nil then fix .. ", or remove the test" else nil end
end

--- Returns the fix for comparing two types that share no value:
--- - a non-nil value against `nil`: drop the test.
--- - a value declared optional that an earlier test showed is not nil: name that test.
--- - a number against text: convert one side.
--- - otherwise: compare values of one type.
function Operators.disjoint_fix(ctx: Ctx, node: Ast.Binary, left: Type, right: Type): string
  local shown, other = left, right
  local subject_node = node.left
  if left.tag == "nil" then
    shown, other, subject_node = right, left, node.right
  end
  if other.tag == "nil" and shown.tag ~= "nil" then
    -- A local narrowed to `nil` is compared with a value written there: `ok == true` where `ok` is nil.
    local written, empty = peel(subject_node), if left.tag == "nil" then node.left else node.right end
    if peel(empty).kind ~= "Nil" and (written.kind == "Boolean" or written.kind == "String" or written.kind == "Integer" or
        written.kind == "Float" or written.kind == "Unary" or written.kind == "Binary") then
      return "remove the test: " .. quoted(text_of(ctx, empty)) .. " is nil here"
    end
    local place = Places.place_of(ctx, ctx.flow, subject_node)
    if place ~= nil and nilable(place.declared) then
      local line = Narrowing.settled_at(ctx, ctx.flow, subject_node)
      return "remove the test: " .. (if line ~= nil then "the test on line " .. tostring(line) else "the code above it" end) ..
        " already shows that " .. quoted(text_of(ctx, subject_node)) .. " is not nil here"
    end
    return quoted(text_of(ctx, subject_node)) .. " is never nil: remove the test, or give it a type that allows nil (`" ..
      show(ctx, ctx.store:optional(shown)) .. "`) where it is made"
  end
  local texty, numbery = all_text(left) or all_text(right), below(ctx, left, ctx.store.number) or
    below(ctx, right, ctx.store.number)
  if texty and numbery then
    return "convert one side so both have the same type: `tostring(n) == s`, or `tonumber(s) == n`"
  end
  return "compare values of the same type, or remove the test"
end

--- Returns the integer value of an integer literal or its negation (`-1`), or nil otherwise (including the negation
--- of the least integer).
function Operators.literal_integer(e: Ast.Node): integer?
  local at = peel(e)
  if (at.kind == "Integer") then return at.value end
  if (at.kind == "Unary") and at.op == "-" then
    local inner = peel(at.operand)
    if (inner.kind == "Integer") and inner.value ~= math.mininteger then return -inner.value end
  end
  return nil
end

--- Returns the bounds of `s:sub(i, j)` when both are literals of the same sign (`sub(1, 19)`, `sub(-3)`). Returns 0,
--- 0 otherwise (which is never a same-sign bound), including when a bound exceeds 2^53 and arithmetic on it may not
--- fit.
function Operators.literal_range(e: Ast.Node): integer, integer
  local at = peel(e)
  if not ((at.kind == "MethodCall") and at.name == "sub") or #at.args < 1 or #at.args > 2 then
    return 0, 0
  end
  local i = Operators.literal_integer(assert(at.args[1]))
  local j = if #at.args == 2 then Operators.literal_integer(assert(at.args[2])) else -1 end
  if i == nil or j == nil or (i > 0) ~= (j > 0) or i == 0 or j == 0 then return 0, 0 end
  local most <const> = 1 << 53
  if i > most or i < -most or j > most or j < -most then return 0, 0 end
  return i, j
end

--- Returns a rewrite of `node` (`s:sub(i, j) == "..."`) when `range` is shorter than the `n`-byte string it is
--- compared against, extending the range to `n` bytes and rewriting the whole test. Returns nil if the range counts
--- from both ends.
local function short_range_rewrite(ctx: Ctx, node: Ast.Binary, range: Ast.MethodCall, i: integer, j: integer,
                                   n: integer): Codes.Rewrite?
  if Context.holds_comment(ctx, node) then return nil end
  local object = full_text(ctx, range.object)
  local made: string
  if i > 0 then
    made = object .. ":sub(" .. tostring(i) .. ", " .. tostring(i + n - 1) .. ")"
  elseif j == -1 then
    made = object .. ":sub(" .. tostring(-n) .. ")"
  else
    return nil
  end
  local left = if peel(node.left) == range then made else full_text(ctx, node.left) end
  local right = if peel(node.right) == range then made else full_text(ctx, node.right) end
  return { before = "", after = "", text = left .. " " .. node.op .. " " .. right }
end

--- Checks `s:sub(1, 19) == "local function test_"`: a literal longer than the range can never match what the range
--- returns, which catches a miscounted prefix.
function Operators.short_range(ctx: Ctx, node: Ast.Binary)
  local range, literal = peel(node.left), peel(node.right)
  if not (literal.kind == "String") then range, literal = literal, range end
  if not (literal.kind == "String") or not (range.kind == "MethodCall") or ctx.string_subs[range.id] ~= true then
    return
  end
  local i, j = Operators.literal_range(range)
  if i == 0 then return end
  local most, n = math.max(0, j - i + 1), #literal.value
  if n <= most then return end
  local object = text_of(ctx, range.object)
  local fix = if i > 0 then "write `" .. object .. ":sub(" .. tostring(i) .. ", " .. tostring(i + n - 1) .. ")`"
    elseif j == -1 then "write `" .. object .. ":sub(" .. tostring(-n) .. ")`"
    else "make the range " .. tostring(n) .. (if n == 1 then " byte" else " bytes" end) .. " long" end
  report(ctx, "compare_disjoint", node, subject(ctx, range) .. " has at most " .. tostring(most) ..
      (if most == 1 then " byte" else " bytes" end) .. " and " ..
      subject(ctx, literal) .. " has " .. tostring(n) .. ": the test is never " ..
      (if node.op == "==" then "true" else "false" end),
    fix .. ", which is as long as the string", nil, nil, short_range_rewrite(ctx, node, range, i, j, n))
end

--- `a == b` and `a ~= b`: both sides overlap, else the test is dead.
function Operators.equality(ctx: Ctx, node: Ast.Binary, left: Type, right: Type)
  if not Operands.overlaps(ctx, left, right) then
    report(ctx, "compare_disjoint", node, subject(ctx, node.left) .. " is " .. tq(ctx, left) .. " and " ..
        subject(ctx, node.right) .. " is " .. tq(ctx, right) .. ", which share no value: the test is never " ..
        (if node.op == "==" then "true" else "false" end),
      Operators.optional_fix(ctx, node) or Operators.disjoint_fix(ctx, node, left, right),
      { show(ctx, left), show(ctx, right) })
  else
    Operators.short_range(ctx, node)
  end
end

--- `a < b` and the rest: two numbers or two strings.
--- Notes that the comparison `node` runs code of the program, which may shorten any array, as a call may.
function Operators.runs(ctx: Ctx, node: Ast.Binary)
  ctx.runs[node.id] = true
  ctx.flow = Flow.forget_lengths(ctx.flow)
end

function Operators.ordered(ctx: Ctx, node: Ast.Binary, left: Type, right: Type)
  local l, r = left, right
  local function number(t: Type): boolean
    return t.tag == "integer" or t.tag == "number" or is_integer_enum(t)
  end
  if l.tag == "invalid" or r.tag == "invalid" or l.tag == "never" or r.tag == "never" then
    return
  end
  if (number(l) and number(r)) or (all_text(l) and all_text(r)) then
    return
  end
  -- Two values of one parameter bounded by `Ordered` are both numbers or both strings; one bounded by `Numeric` is a number.
  if l == r and Operands.bounded_by(ctx, l, "Ordered") then
    Operators.runs(ctx, node)
    return
  end
  -- Two values of a class compare through the metamethod it declares: `<` and `>` call `__lt`, `<=` and `>=` `__le`.
  if l == r and (l.tag == "named") and l.decl.kind == "class" and not l.value then
    local meta = if node.op == "<" or node.op == ">" then "__lt" else "__le" end
    if Types.declares_method(l, meta) then
      Operators.runs(ctx, node)
      return
    end
    Operands.bad_operand(ctx, node.left, l, node.op, "numbers, strings, or values of a class that declares `" .. meta .. "`",
      if Naming.fixed(ctx, l.decl.module) then Operands.COMPARE_PARTS else
        "declare `function " .. meta .. "(self, other: " .. show(ctx, l) .. "): boolean` in " .. tq(ctx, l) end)
    return
  end
  if (Operands.bounded_by(ctx, l, "Numeric") or number(l)) and (Operands.bounded_by(ctx, r, "Numeric") or number(r)) then
    return
  end
  -- A value of a class compares only with another of the same class, which is given to its metamethod.
  local function class_of(t: Type): boolean
    return (t.tag == "named") and t.decl.kind == "class" and not t.value
  end
  if class_of(l) or class_of(r) then
    local fix = "compare two values of the same class, which " .. quoted(node.op) .. " gives to its `" ..
      (if node.op == "<" or node.op == ">" then "__lt" else "__le" end) .. "`: it converts nothing"
    if class_of(l) then
      Operands.bad_operand(ctx, node.right, r, node.op, "a value of " .. tq(ctx, l) .. ", as its left operand is", fix)
    else
      Operands.bad_operand(ctx, node.left, l, node.op, "a value of " .. tq(ctx, r) .. ", as its right operand is", fix)
    end
    return
  end
  local fix = "compare two numbers or two strings: " .. quoted(node.op) .. " converts nothing"
  if number(l) or all_text(l) then
    local wanted = if number(l) then "a number" else "a string" end
    if nilable(r) or r.tag == "any" or (r.tag == "var") then
      Operands.bad_operand(ctx, node.right, r, node.op, wanted .. ", as its left operand is", fix)
    else
      Operands.bad_operand(ctx, node.right, r, node.op, wanted .. ", as its left operand is", fix)
    end
  elseif number(r) or all_text(r) then
    Operands.bad_operand(ctx, node.left, l, node.op, (if number(r) then "a number" else "a string" end) .. ", as its right operand is", fix)
  else
    Operands.bad_operand(ctx, node.left, l, node.op, "numbers or strings", fix)
  end
end

--- Returns the result type of a refused operation whose outcomes are `types`: what they join to, or their union. A
--- marker may hold the refusal, and later errors on the value are still found.
local function one_of(ctx: Ctx, types: {Type}): Type
  for _, t in ipairs(types) do
    if t.tag == "invalid" then return t end
  end
  return join(ctx, types) or ctx.store:union(types)
end

--- Returns the type of a value of type `t` where it is true (`holds` is true), or where it is `false` or nil (`holds`
--- is false). Returns `never` if no member of `t` fits.
local function where_it_holds(ctx: Ctx, t: Type, holds: boolean): Type
  local store = ctx.store
  if t.tag == "any" and not holds then return store:optional(store:atom("false")) end
  local kept: mut {Type} = {}
  if not holds and nilable(t) then kept[1] = ctx.nil_type end
  for _, m in ipairs(members_of(store, store:non_nil(t))) do
    if m.tag == "boolean" then
      kept[#kept + 1] = store:atom(if holds then "true" else "false" end)
    elseif m.tag == "any" or m.tag == "var" or m.tag == "invalid" or (m.tag == "false") ~= holds then
      kept[#kept + 1] = m
    end
  end
  return if #kept == 0 then store.never else store:union(kept) end
end

--- Returns `t`, a part of the type `left` of a refused `and` or `or`'s left operand `node`. If `left` is itself a
--- refused `and` or `or`, it has a type only where a marker holds it, on whatever line that is.
local function kept_left(ctx: Ctx, node: Ast.Exp, left: Type, t: Type): Type
  local told = ctx.refused_logic[peel(node).id] == true
  return if told and left.tag ~= "invalid" then t else Context.kept(ctx, node, t) end
end

--- `a or b`: both booleans, or a `T?` replaced by a default of its own type, or of another that `expected` takes beside it.
function Operators.disjunction(ctx: Ctx, node: Ast.Binary, left: Type, expected: Type?): Type
  local store = ctx.store
  local left_kind = if left.tag == "invalid" then "bad" else condition_kind(ctx, node.left, left, node) end
  if left_kind == "bad" then
    -- The left operand was refused, like `c and x` in `c and x or y`. The whole expression returns the left where it
    -- holds, or the right.
    ctx.refused_logic[node.id] = true
    local held = kept_left(ctx, node.left, left, where_it_holds(ctx, left, true))
    if held.tag == "invalid" then
      local _ = ctx.walk.expr(ctx, node.right, nil)
      return held
    end
    local wanted = if held.tag == "never" or has_enum(ctx, held) then expected else expected or held end
    return one_of(ctx, { held, ctx.walk.expr(ctx, node.right, wanted) })
  end
  if left_kind == "bool" then
    local right = ctx.walk.expr(ctx, node.right, expected)
    ctx.right_types[node.id] = right
    -- A `never` left cannot occur: the result is the right operand's, as in the `T?` path below, where `join` drops `never`.
    if left.tag == "never" then
      return right
    end
    if is_bool(right) or right.tag == "never" or right.tag == "invalid" then
      return store.boolean
    end
    -- The left operand is returned only when it is true. A right operand that is `true` or nil (`ok`, an effect's
    -- `true?`) therefore makes the `or` a `true?`, a condition like the right.
    if nilable(right) and store:non_nil(right).tag == "true" then
      return right
    end
    -- Only a condition discards the value `or` returns. A non-nil, non-boolean right side is truthy there.
    local non_nil = store:non_nil(right)
    local rewrite: Codes.Rewrite? = nil
    if ctx.condition_logic[node.id] == true and nilable(right) and Types.present(non_nil) and
        not Types.may_be_false(non_nil) and not Context.holds_comment(ctx, node) then
      rewrite = { before = "", after = "", text = full_text(ctx, node.left) .. " or " ..
          full_text(ctx, node.right) .. " ~= nil" }
    end
    report(ctx, "or_mix", node, subject(ctx, node.left) .. " is a boolean and " .. subject(ctx, node.right) .. " is " ..
        tq(ctx, right) .. ": `or` of a boolean and another type returns either",
      "write the test: `if " .. text_of(ctx, node.left) .. " then ... else ... end`, or make both operands booleans",
      { show(ctx, left), show(ctx, right) }, nil, rewrite)
    ctx.refused_logic[node.id] = true
    return Context.kept(ctx, node, one_of(ctx, { store:atom("true"), right }))
  end
  local kept = store:non_nil(left)
  -- An enum is not the position of a string: `x or "lit"` joins to `string`.
  local right: Type
  if kept.tag == "never" or has_enum(ctx, kept) then
    right = ctx.walk.expr(ctx, node.right, expected)
  else
    right = ctx.walk.expr(ctx, node.right, kept)
  end
  if right.tag == "invalid" then
    return right
  end
  local both = join(ctx, { kept, right })
  if both == nil then
    -- No common type, but the position may take each: the left is never false, so the `or` replaces nil alone.
    if expected ~= nil and expected.tag ~= "any" and not Types.may_be_false(kept) and
        Context.accepts(ctx, kept, expected) and Context.accepts(ctx, right, expected) then
      -- Use the expected type, as an `if` does: a `{string | integer}` is read where a `{string} | {integer}` is not.
      return if nilable(right) then expected else store:non_nil(expected) end
    end
    -- The test narrows a place alone, and the value of an `if` whose arms differ needs a type from where it stands.
    local text, bind = text_of(ctx, node.left), ""
    if Places.place_of(ctx, ctx.flow, node.left) == nil then
      bind = "bind the value to a new local (`local v = " .. text .. "`) and "
      text = "v"
    end
    local choice = "if " .. text .. " ~= nil then " .. text .. " else " .. text_of(ctx, node.right) .. " end"
    local shown = show(ctx, store:union({ kept, right }))
    -- A declaration used as a value has no type to write.
    if (expected == nil or expected.tag == "any") and shown:find("(declaration)", 1, true) == nil then
      choice = "local w: " .. shown .. " = " .. choice
    end
    report(ctx, "or_mix", node, subject(ctx, node.left) .. " is " .. tq(ctx, left) .. " and " .. subject(ctx, node.right) ..
        " is " .. tq(ctx, right) .. ", which have no common type for the default",
      "give a default of " .. tq(ctx, kept) .. ", or, where either may stand, " .. bind .. "write the test: `" .. choice .. "`", { show(ctx, left), show(ctx, right) })
    ctx.refused_logic[node.id] = true
    return Context.kept(ctx, node, store:union({ kept, right }))
  end
  return both
end

--- Returns the rewrite of `c and x or y` (`parent`, with `node` as `c and x`) to `if c then x else y end` when `x`
--- (of type `right`) is never false or nil, so both forms return the same value. Returns nil if `x` may be false or
--- nil, where the `if` expression returns a different value.
function Operators.ternary_rewrite(ctx: Ctx, node: Ast.Binary, parent: Ast.Binary, right: Type): Codes.Rewrite?
  if Types.may_be_false(right) or not Types.present(right) or Context.holds_comment(ctx, parent) then
    return nil
  end
  return { before = "", after = "", text = "if " .. full_text(ctx, node.left) .. " then " .. full_text(ctx, node.right) ..
      " else " .. full_text(ctx, parent.right) .. " end" }
end

--- `a and b`: both booleans, or a `T?` guarding a value, which is optional.
function Operators.conjunction(ctx: Ctx, node: Ast.Binary, left: Type, expected: Type?): Type
  local store = ctx.store
  local left_kind = if left.tag == "invalid" then "bad" else condition_kind(ctx, node.left, left, nil, "and") end
  if left_kind == "bad" then
    ctx.refused_logic[node.id] = true
    local short = kept_left(ctx, node.left, left, where_it_holds(ctx, left, false))
    local answered = ctx.walk.expr(ctx, node.right, if short.tag == "invalid" then nil else expected end)
    return one_of(ctx, { short, answered })
  end
  if left_kind == "true" then
    -- The left is always present, so `and` returns the right.
    local answered = ctx.walk.expr(ctx, node.right, expected)
    ctx.right_types[node.id] = answered
    return answered
  end
  -- A `never` left cannot occur, so it is no boolean: the result is the right operand or nil, as for a `T?` left.
  local boolean = left_kind == "bool" and left.tag ~= "never"
  local right = ctx.walk.expr(ctx, node.right, if boolean then expected else nil end)
  ctx.right_types[node.id] = right
  if right.tag == "invalid" then
    return right
  end
  if boolean then
    if is_bool(right) or right.tag == "never" then
      return store.boolean
    end
    local parent = ctx.ternaries[node.id]
    if parent ~= nil then
      report(ctx, "and_ternary", parent, subject(ctx, parent) .. " is a ternary: it returns " .. subject(ctx, parent.right) ..
          " when " .. subject(ctx, node.right) .. " is false or nil",
        "use the `if` expression: `if " .. text_of(ctx, node.left) .. " then " .. text_of(ctx, node.right) .. " else " ..
          text_of(ctx, parent.right) .. " end`, which ends with `end`",
        nil, nil, Operators.ternary_rewrite(ctx, node, parent, right))
      ctx.refused_logic[node.id] = true
      return Context.kept(ctx, parent, one_of(ctx, { store:atom("false"), right }))
    end
    report(ctx, "or_mix", node, subject(ctx, node.left) .. " is a boolean and " .. subject(ctx, node.right) .. " is " ..
        tq(ctx, right) .. ": `and` returns the left operand when it is false",
      "write the test: `if " .. text_of(ctx, node.left) .. " then ... end`, or make both operands booleans",
      { show(ctx, left), show(ctx, right) })
    ctx.refused_logic[node.id] = true
    return Context.kept(ctx, node, one_of(ctx, { store:atom("false"), right }))
  end
  return store:optional(right)
end

--- Checks `a and b` and `a or b` whose left operand has type `left`. The right operand is evaluated under the state
--- where the left is true (`and`) or false (`or`). The state after the expression merges both exits: the left's
--- short-circuit and the right's end (which a call that never returns does not reach).
function Operators.logical(ctx: Ctx, node: Ast.Binary, left: Type, expected: Type?): Type
  local is_and = node.op == "and"
  ctx.refused_logic[node.id] = nil
  local from = ctx.flow
  local ly, ln = ctx.walk.edges(ctx, from, node.left)
  local into, short = ly, ln
  if not is_and then
    into, short = ln, ly
  end
  ctx.flow = into
  local result: Type
  local outer, outer_from = ctx.joining, ctx.joining_from
  ctx.joining, ctx.joining_from = node, from
  if is_and then
    result = Operators.conjunction(ctx, node, left, expected)
  else
    result = Operators.disjunction(ctx, node, left, expected)
  end
  ctx.joining, ctx.joining_from = outer, outer_from
  local after = ctx.flow
  local ry, rn = ctx.walk.edges(ctx, after, node.right)
  local yes, no = ry, merge(ctx, ln, rn)
  if not is_and then
    yes, no = merge(ctx, ly, ry), rn
  end
  local met = merge(ctx, short, after)
  ctx.edges[node.id] = { post = met, yes = yes, no = no }
  ctx.flow = met
  return result
end

--- The operators by how a reader groups them. `mixed` compares these names.
local FAMILY <const>: {string: string} = {
  ["or"] = "or", ["and"] = "and", ["<"] = "compare", [">"] = "compare", ["<="] = "compare", [">="] = "compare",
  ["~="] = "compare", ["=="] = "compare", ["|"] = "bits", ["~"] = "bits", ["&"] = "bits", ["<<"] = "bits",
  [">>"] = "bits", [".."] = "join", ["+"] = "add", ["-"] = "add", ["*"] = "multiply", ["/"] = "multiply",
  ["//"] = "multiply", ["%"] = "multiply", ["^"] = "power",
}

--- Operator families that can stand without parentheses as an operand of an outer family: standard arithmetic
--- precedence, comparisons of computed values, and conditions made of comparisons.
local BARE <const>: {string: {string: boolean}} = {
  ["or"] = { compare = true }, ["and"] = { compare = true },
  compare = { join = true, add = true, multiply = true, power = true },
  add = { add = true, multiply = true, power = true },
  multiply = { power = true },
  -- `..` takes no number, so its own refusal (`concat_type`) reports these with a `tostring( )` that shows the order.
  join = { add = true, multiply = true, power = true },
}

--- The operators whose operands group either way with one result, so `a op b op c` needs no parentheses. `+` and `-` are
--- in [`BARE`].
local ASSOCIATIVE <const>: {string: boolean} = {
  ["or"] = true, ["and"] = true, ["|"] = true, ["~"] = true, ["&"] = true, [".."] = true, ["*"] = true,
}

--- Reports an unparenthesized operand `inner` of `op` when a reader must remember the order of the two operators.
--- `outer` is the family of `op`, or nil for a unary operator. The rewrite adds the parentheses that Lua reads there,
--- so the meaning stays the same.
local function mixed(ctx: Ctx, op: string, outer: string?, inner: Ast.Exp)
  local other: string
  if inner.kind == "Binary" then
    other = inner.op
    local family = FAMILY[other]
    if outer ~= nil and family ~= nil then
      local bare = BARE[outer]
      if (other == op and ASSOCIATIVE[op] == true) or (bare ~= nil and bare[family] == true) then
        return
      end
    end
  elseif (inner.kind == "Unary" and inner.op == "not") or inner.kind == "IsTest" then
    other = if inner.kind == "IsTest" then "is" else "not" end
    if outer == nil or op == "and" or op == "or" then return end
  else
    return
  end
  report(ctx, "mixed_operators", inner, "`" .. other .. "` and `" .. op .. "` stand together with no parentheses: " ..
      subject(ctx, inner) .. " is read first",
    "write `(" .. text_of(ctx, inner) .. ")`, as `cosmic fix` does, or put the parentheses where you mean them", nil, nil,
    { before = "(", after = ")" })
end

--- Whether `t` is a boolean and nothing else.
local function plain_boolean(t: Type): boolean
  return t.tag == "boolean" or t.tag == "true" or t.tag == "false"
end

--- Whether evaluating `e` runs a function or makes a table, so a second evaluation may give a different result.
local function runs(e: Ast.Exp): boolean
  return Ast.any(e, function(n: Ast.Node): boolean
    return n.kind == "Call" or n.kind == "MethodCall" or n.kind == "Table" or n.kind == "FunctionLit"
  end)
end

--- Adds the operands of an `op` chain in `e` to `out` in order, or `e` itself if `e` is not an `op` expression.
local function operands_of(e: Ast.Exp, op: string, out: mut {Ast.Exp})
  local at = peel(e)
  if at.kind == "Binary" and at.op == op then
    operands_of(at.left, op, out)
    operands_of(at.right, op, out)
  else
    out[#out + 1] = e
  end
end

--- Empties `said`: an expression after a call may give a different result than before it.
local function clear(said: mut {string: boolean})
  for text in pairs(said) do
    said[text] = nil
  end
end

--- Reports each operand in the `op` chain `added` that is already in `said` (same text, with nothing run since). Then
--- adds the operands of `added` to `said`.
local function repeated(ctx: Ctx, op: string, added: Ast.Exp, said: mut {string: boolean}, told: boolean)
  local operands: mut {Ast.Exp} = {}
  operands_of(added, op, operands)
  for _, e in ipairs(operands) do
    if runs(e) then
      clear(said)
    else
      local text = full_text(ctx, peel(e))
      if said[text] == true and not told then
        report(ctx, "condition_repeated", e, quoted(text_of(ctx, e)) .. " is an operand of this " .. quoted(op) .. " already, so here " ..
            "it is always " .. (if op == "and" then "true" else "false" end), "remove it, or write the test you mean in its place")
      end
      said[text] = true
    end
  end
end

--- Reports an operand of `node` (an `and` or `or`) that already appears in its chain. A chain is read from its first
--- operator on, and each operator passes what it saw to the next. `told` is true when the right operand already has
--- an error of its own (for example, testing against nil after an earlier operand ruled out nil). That keeps one
--- mistake to one error. `told` is also true when the right operand is the value of the chain.
function Operators.repeats(ctx: Ctx, node: Ast.Binary, told: boolean)
  if ctx.quiet > 0 then return end
  local left = peel(node.left)
  local goes_on = left.kind == "Binary" and left.op == node.op
  local said: mut {string: boolean} = if goes_on then ctx.said_operands[left.id] or {} else {} end
  ctx.said_operands[left.id] = nil
  if not goes_on then repeated(ctx, node.op, node.left, said, false) end
  repeated(ctx, node.op, node.right, said, told)
  ctx.said_operands[node.id] = said
end

--- Reports a condition `cond` in an `if` chain that an earlier condition already ruled out. `failed` holds the `or`
--- operands of earlier conditions, which are false when `cond` is evaluated. Adds the `or` operands of `cond` to
--- `failed`. `reached` is whether control reaches `cond` (false when earlier branches already took every member of a
--- value). `told` is true when `cond` already has an error of its own.
function Operators.arm_repeats(ctx: Ctx, cond: Ast.Exp, failed: mut {string: boolean}, reached: boolean, told: boolean)
  if ctx.quiet > 0 then return end
  local tests: mut {Ast.Exp} = {}
  if runs(cond) then
    clear(failed)
  else
    operands_of(cond, "or", tests)
  end
  local found: mut {string} = {}
  local said = told
  for _, test in ipairs(tests) do
    local parts: mut {Ast.Exp} = {}
    operands_of(test, "and", parts)
    for _, part in ipairs(parts) do
      if failed[full_text(ctx, peel(part))] == true and not told then
        said = true
        report(ctx, "condition_repeated", part, quoted(text_of(ctx, part)) .. " is a condition of this `if` already, and this one " ..
            "is checked only when that is false", "remove this branch, or write the test you mean in its place")
      end
    end
    found[#found + 1] = full_text(ctx, peel(test))
  end
  if not reached and not said then
    report(ctx, "condition_repeated", cond, "the branches before this one take every value there is, so " .. subject(ctx, cond) ..
        " is never checked", "remove this branch, or write the test you mean in its place")
  end
  for _, text in ipairs(found) do
    failed[text] = true
  end
end

--- A binary expression whose left operand has type `left`.
function Operators.binary(ctx: Ctx, node: Ast.Binary, left: Type, expected: Type?): Type
  local store = ctx.store
  local op = node.op
  -- A refused `and` (such as a ternary) is fixed first: its own rewrite rewrites the `or` too.
  local family = FAMILY[op]
  if op ~= "or" or (left.tag ~= "invalid" and ctx.refused_logic[node.left.id] ~= true) then
    mixed(ctx, op, family, node.left)
  end
  mixed(ctx, op, family, node.right)
  if op == "or" or op == "and" then
    local before = #ctx.errors
    local t = Operators.logical(ctx, node, left, expected)
    -- An `and` evaluates to its last operand, so `s and n and s` is `s`. Only an `and` of plain booleans is checked
    -- for repeats.
    Operators.repeats(ctx, node, #ctx.errors > before or (op == "and" and not (plain_boolean(left) and plain_boolean(t))))
    return t
  end
  local outer = ctx.comparing
  if op == "==" or op == "~=" then ctx.comparing = node end
  local right = ctx.walk.expr(ctx, node.right, if op == "==" or op == "~=" then left else nil end)
  ctx.comparing = outer
  if op == ".." then
    local l, r = Operands.string_operand(ctx, node.left, left), Operands.string_operand(ctx, node.right, right)
    return if l and r then store.string else Context.kept(ctx, if l then node.right else node.left end, store.string) end
  elseif ARITHMETIC[op] == true or DIVISION[op] == true then
    local l, r = Operands.arithmetic_operand(ctx, node.left, left, op), Operands.arithmetic_operand(ctx, node.right, right, op)
    if l == 0 or r == 0 then
      return Context.kept(ctx, if l == 0 then node.left else node.right end, store.number)
    end
    if (l == 3 or r == 3) and ARITHMETIC[op] == true then
      -- A `Numeric` parameter is `integer` or `number`. With itself or an integer, the operation keeps the
      -- parameter's type. In Lua, arithmetic on two integers gives an integer, and with a float gives a float.
      if l == 3 and (r == 1 or right == left) then
        return left
      elseif r == 3 and l == 1 then
        return right
      end
    end
    return if l == 1 and r == 1 and ARITHMETIC[op] == true then store.integer else store.number end
  elseif BITWISE[op] == true then
    local l, r = Operands.integer_operand(ctx, node.left, left, op), Operands.integer_operand(ctx, node.right, right, op)
    return if l and r then store.integer else Context.kept(ctx, if l then node.right else node.left end, store.integer) end
  elseif ORDERED[op] == true then
    Operators.ordered(ctx, node, left, right)
    return store.boolean
  end
  local left_node = node.left
  if (left_node.kind == "String") and has_enum(ctx, right) then
    ctx.comparing = node
    local _ = string_literal(ctx, left_node, right)
    ctx.comparing = outer
  end
  Operators.equality(ctx, node, left, right)
  return store.boolean
end

--- A unary expression whose operand has type `operand`.
function Operators.unary(ctx: Ctx, node: Ast.Unary, operand: Type): Type
  local op = node.op
  -- Only `^` binds tighter than a sign or `not`, so no other operator appears unparenthesized as a unary operand.
  mixed(ctx, op, nil, node.operand)
  if op == "not" then
    local _ = condition_kind(ctx, node.operand, operand, nil, "not")
    return ctx.store.boolean
  elseif op == "#" then
    return if Operands.length_operand(ctx, node.operand, operand) then ctx.store.integer else
      Context.kept(ctx, node.operand, ctx.store.integer) end
  elseif op == "-" then
    local c = Operands.arithmetic_operand(ctx, node.operand, operand, "-")
    if c == 3 then
      return operand
    end
    return if c == 1 then ctx.store.integer elseif c == 2 then ctx.store.number else
      Context.kept(ctx, node.operand, ctx.store.number) end
  end
  return if Operands.integer_operand(ctx, node.operand, operand, "~") then ctx.store.integer else
    Context.kept(ctx, node.operand, ctx.store.integer) end
end

--- Whether a value of type `value` may be a `tested`. As for `==`, this holds when some member of one type is below
--- some member of the other (a class below the value's interface, or a number below `number`). `any`, `invalid`, and
--- type variables (which surrounding code may instantiate as the type) overlap everything.
function Operators.testable(ctx: Ctx, value: Type, tested: Type): boolean
  if value == tested or value.tag == "any" or tested.tag == "any" or value.tag == "invalid" or tested.tag == "invalid" or
      value.tag == "never" or tested.tag == "never" then
    return true
  end
  local store = ctx.store
  for _, x in ipairs(members_of(store, value)) do
    for _, y in ipairs(members_of(store, tested)) do
      if x == y or (x.tag == "var") or (y.tag == "var") or below(ctx, x, y) or below(ctx, y, x) then
        return true
      end
    end
  end
  return false
end

--- `e is T`: a test of a run-time tag.
function Operators.is_test(ctx: Ctx, node: Ast.IsTest, value: Type): Type
  local tested = ctx.lowered.types[node.type.id] or ctx.invalid
  if tested.tag == "invalid" or value.tag == "invalid" then
    return ctx.store.boolean
  end
  Tests.parenthesized(ctx, node)
  Operators.tested(ctx, node, node.type, node.value, value, tested)
  return ctx.store.boolean
end

--- Whether a union test checks everything that makes a value an `m`. A Lua type, a class, and an enum are checked in
--- full. Any other type is checked by its Lua type alone, leaving its contents unchecked.
local function told(m: Type): boolean
  if (m.tag == "named") then
    return not m.value and (m.decl.kind == "class" or m.decl.kind == "enum")
  end
  return m.tag ~= "array" and m.tag ~= "map" and m.tag ~= "fn" and m.tag ~= "var"
end

--- Returns a member of `value` and a member of the union `tested` that a test for `tested` may mistake it for. Both
--- have the same Lua type, and the test checks no more than that for the second ([`told`]). Returns nil if the test
--- is right for every value.
local function mistaken(ctx: Ctx, value: Type, tested: Type): Type?, Type?
  for _, m in ipairs(members_of(ctx.store, tested)) do
    if not told(m) then
      for _, x in ipairs(members_of(ctx.store, value)) do
        local kind = if Operands.bounded_by(ctx, x, "Numeric") then "number" else Tests.lua_kind(x) end
        if (kind == "" or kind == Tests.lua_kind(m)) and x.tag ~= "never" and not below(ctx, x, tested) then
          return x, m
        end
      end
    end
  end
  return nil, nil
end

--- Reports a type test at `node` (`value_node` of type `value` against `tested`, written as `type_node`) when Lua
--- cannot check it at run time. Also records how the code generator identifies a record ([`Check.Checked`]'s `tags`).
function Operators.tested(ctx: Ctx, node: Ast.Node, type_node: Ast.Type, value_node: Ast.Node, value: Type, tested: Type)
  local store = ctx.store
  local written = "`is " .. show(ctx, tested) .. "`"
  local function refuse(why: string, fix?: string)
    report(ctx, "is_on_record", node, written .. " cannot be told by a run-time tag: " .. why,
      fix or "test a tag (`x.kind == \"...\"`), declare a class, or validate the data with a [`cosmic.shape`] validator",
      { show(ctx, tested) })
  end
  local library = ctx.program.globals["table"]
  if (tested.tag == "named") and library ~= nil and tested.decl == library.decl then
    return
  end
  local before = #ctx.errors
  local tag = if (tested.tag == "named") and tested.decl.kind == "record" then Tests.record_tag(ctx, value, tested) else nil end
  local untold: Type? = nil
  -- The class whose metatable the test reads: `tested` itself, or a class member of the union alias that the test
  -- cannot check.
  local class: Types.Named? = nil
  if (tested.tag == "named") and tested.decl.kind == "class" then
    class = tested
  end
  if (tested.tag == "union") then
    -- A union alias is tested member by member. Testing a record member would require the code generator to emit a
    -- check for the alias at each use, which it does not do, so the test is refused.
    for _, m in ipairs(members_of(store, tested)) do
      if untold == nil and (m.tag == "named") and m.decl.kind == "record" and not m.value then
        untold = m
      end
      if class == nil and (m.tag == "named") and m.decl.kind == "class" and
          (#m.args > 0 or TableLiterals.out_of_reach(ctx, m.decl) ~= "") then
        class = m
      end
    end
  end
  if tag ~= nil then
    -- The record is the one table the value may be, or the one its tag says.
    ctx.tags[type_node.id] = tag
  elseif untold ~= nil then
    refuse("an alias of a union is tested for each member, and the record " .. tq(ctx, untold) .. " among them cannot be",
      "test each record separately (`v is A or v is B`), which reads its tag")
  elseif (tested.tag == "named") and tested.decl.kind ~= "enum" and tested.decl.kind ~= "class" then
    local word = KIND_WORDS[tested.decl.kind] or "type"
    local tables = Tests.table_members(ctx, value)
    local records = tables ~= nil
    for _, m in ipairs(tables or {}) do
      records = records and (m.tag == "named") and (m.decl.kind == "record" or m.decl.kind == "class")
    end
    if tested.decl.kind == "record" and #tested.args == 0 and tables ~= nil and #tables > 1 and records then
      -- A record is identified by its tag when the other table types the value may hold have tags too.
      refuse(subject(ctx, value_node) .. " is " .. tq(ctx, value) .. ", whose tables no tag field tells apart",
        "give each record of the union a fixed field of its own string literal type (`kind: \"" ..
          (if Types.shape_record(tested.decl) then "name" else tested.decl.name:lower() end) ..
          "\"`), so that `is` tests it, or validate the data with a [`cosmic.shape`] validator")
    else
      refuse((if word:sub(1, 1) == "i" then "an " else "a " end) .. word .. " leaves nothing to test")
    end
  elseif class ~= nil and TableLiterals.out_of_reach(ctx, class.decl) ~= "" then
    local decl = class.decl
    report(ctx, "class_scope", node, written .. " tests the metatable of " .. TableLiterals.out_of_reach(ctx, decl),
      TableLiterals.reach_fix(ctx, decl, "test in " .. quoted(decl.module) .. " with a function of the class (`function " ..
          decl.name .. ".owns(v: any): boolean`), and call it here" ..
          (if tested.tag == "union" then ", beside a test of each other member" else "" end)), { show(ctx, tested) })
  elseif class ~= nil and #class.args > 0 then
    refuse("the metatable tells the class and not its type arguments")
  elseif (tested.tag == "fn") then
    refuse("a function type is tested as `function` and its parameters go unchecked")
  elseif Types.any_table(tested) or (tested.tag == "array" and tested.element.tag == "any") then
    -- The tag is enough when the value cannot be any other kind of table, because each element is untrusted data too.
    for _, x in ipairs(members_of(store, value)) do
      if x.tag ~= "any" and not below(ctx, x, tested) and Tests.lua_kind(x) == "table" then
        refuse(subject(ctx, value_node) .. " may be a " .. tq(ctx, x) .. ", which is a table or a userdata")
        break
      end
    end
  elseif (tested.tag == "array") or (tested.tag == "map") then
    refuse("the tag says `table` and " .. (if value.tag == "any" then "the contents of untrusted data" else "the elements" end) ..
        " go unchecked")
  elseif (tested.tag == "union") then
    local other, taken = mistaken(ctx, value, tested)
    local open: Type? = nil
    for _, m in ipairs(members_of(store, tested)) do
      if m.tag == "var" then open = m end
    end
    if open ~= nil then
      refuse("nothing at run time says what the type parameter " .. tq(ctx, open) .. " among its members is",
        "test the other members, whose types a value shows")
    elseif other ~= nil and taken ~= nil then
      local fix: string? = nil
      if other.tag == "named" and other.decl.kind == "class" and not other.value and #other.args == 0 and
          TableLiterals.out_of_reach(ctx, other.decl) == "" then
        -- A test narrows a place, so a value that is not a place is named in a local first.
        local narrows = Places.place_of(ctx, ctx.flow, value_node) ~= nil
        local place = if narrows then text_of(ctx, value_node) else "v" end
        fix = (if not narrows then "hold the value in a local `v`, and " else "" end) .. "test " .. tq(ctx, other) ..
          " first (`if " .. place .. " is " .. show(ctx, other) .. " then ... elseif " .. place .. " is " .. show(ctx, tested) ..
          " then ...`)"
      end
      refuse("a " .. tq(ctx, taken) .. " among its members is told as any `" .. Tests.lua_kind(taken) .. "`, and " ..
          subject(ctx, value_node) .. " may be " .. (if other.tag == "any" then "any value" else "a " .. tq(ctx, other) end), fix)
    end
  end
  -- Do not report a disjoint error for a test that was already refused.
  if #ctx.errors == before and not Operators.testable(ctx, value, tested) then
    report(ctx, "is_disjoint", node, subject(ctx, node) .. " is always false: " .. subject(ctx, value_node) .. " is " ..
        tq(ctx, value) .. ", and no value of it is " .. tq(ctx, tested),
      "this test is always false: remove it and the branch it guards, or test a type that " .. subject(ctx, value_node) ..
        " can have (" .. tq(ctx, value) .. ")", { show(ctx, value), show(ctx, tested) })
  end
end

--- An `if` expression: conditions, and arms with a common type. Each arm is evaluated under the state where its
--- condition holds and those before it do not.
function Operators.if_expression(ctx: Ctx, node: Ast.IfExp, expected: Type?): Type
  local types: mut {Type} = {}
  local ends: mut {Flow.State} = {}
  local failed: mut {string: boolean} = {}
  local live = ctx.flow.live
  for _, arm in ipairs(node.arms) do
    local before, reached = #ctx.errors, ctx.flow.live or not live
    local _ = condition(ctx, arm.cond)
    Operators.arm_repeats(ctx, arm.cond, failed, reached, #ctx.errors > before)
    local yes, no = ctx.walk.edges(ctx, ctx.flow, arm.cond)
    ctx.flow = yes
    types[#types + 1] = ctx.walk.expr(ctx, arm.value, expected)
    ends[#ends + 1] = ctx.flow
    ctx.flow = no
  end
  types[#types + 1] = ctx.walk.expr(ctx, node.else_value, expected)
  ends[#ends + 1] = ctx.flow
  ctx.flow = merge_all(ctx, ends)
  local both = join(ctx, types)
  if both == nil then
    if expected ~= nil and expected.tag ~= "any" then
      -- No common type, but each arm may be what the position wants.
      local ok = true
      for i, arm in ipairs(node.arms) do
        ok = expect(ctx, arm.value, types[i]!, expected, " as an arm of this `if`") and ok
      end
      local _ = expect(ctx, node.else_value, types[#types]!, expected, " as an arm of this `if`")
      return expected
    end
    if ctx.united_literals[node.id] == true then
      -- An item of a literal united for a type parameter ([`TableLiterals.unite`]): its arms form their union.
      return ctx.store:union(types)
    end
    report(ctx, "arms_differ", node, "the arms of this `if` have no common type: " .. listed(type_names(ctx, types)),
      "type the result: `local name: " .. show(ctx, types[1]!) .. " = if ... end`, or make the arms the same type")
    return Context.kept(ctx, node, ctx.store:union(types))
  end
  return both
end

return Operators
