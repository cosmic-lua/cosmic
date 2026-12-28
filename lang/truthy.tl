--- Determines which expressions the code generator ([`lang.codegen`]) can treat as always truthy. An `if` expression
--- whose middle operand is never false or nil compiles to `c and a or b` instead of an immediately called function.
--- [`Truthy.never_false`] inspects the syntax alone and is the generator's default rule. [`Truthy.typed`] also
--- consults the checker's type report for names, calls, fields and indexes; the build passes it for modules in which
--- the checker found no errors ([`lang.compile_grammar`]).
local Ast = require("lang.ast")
local Types = require("lang.types")

local record Truthy
  --- Returns true if `e` can be neither false nor nil based on its syntax alone: a literal other than `false`, a
  --- table, a function, an arithmetic or concatenation expression (the language has no metamethod that can make one
  --- produce false), or any of those parenthesized or cast. A cast does not make a value truthy: `v as string` is
  --- false or nil when `v` is. This is the condition a middle operand must meet for an `if` expression to compile as
  --- `c and a or b`, and what a code generator may treat as truthy.
  never_false: function(e: Ast.Exp): boolean

  --- Returns a predicate that accepts everything [`never_false`] accepts, plus a name, call, method call, field or
  --- index (parenthesized or not) whose type in `types` can be neither false nor nil. `types` is the checker's type
  --- report keyed by node id ([`lang.check`]'s [`Checked.types`]). A type can be neither false nor nil when
  --- [`Types.present`] is true and [`Types.may_be_false`] is false: none of its members is `boolean`, `false`, `nil`,
  --- `any`, `never`, `invalid` or a type variable. A cast does not read its type from `types` because a cast is a
  --- promise, not a value. Pass `types` only for a module in which the checker found no errors, because an error held
  --- by a marker may allow a value to be nil when its type says it is not. The rule still trusts what other modules
  --- declare (the results of their functions and the fields of their records) and what callers pass. If one of those
  --- lies, held by a marker there, the `if` expression evaluates to its `else` value in place of nil, and a checked
  --- run's boundary checks ([`lang.boundary_checks`]) catch the lie.
  typed: function(types: {integer: Types.Type}): function(e: Ast.Exp): boolean
end

--- The operators that give a number or a string.
local NUMBERY <const>: {string: boolean} = {
  ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true, ["^"] = true,
  [".."] = true, ["&"] = true, ["|"] = true, ["~"] = true, ["<<"] = true, [">>"] = true,
}

function Truthy.never_false(e: Ast.Exp): boolean
  local cur: Ast.Node = e
  while true do
    if (cur.kind == "Paren") then
      cur = cur.inner
    elseif (cur.kind == "Cast") then
      -- A cast is a promise about the type, not a value: `v as string` is false or nil when `v` is.
      cur = cur.value
    elseif (cur.kind == "Binary") then
      return NUMBERY[cur.op] == true
    elseif (cur.kind == "Unary") then
      local op = cur.op
      return op == "-" or op == "#" or op == "~"
    elseif (cur.kind == "Boolean") then
      return cur.value
    else
      return (cur.kind == "String") or (cur.kind == "Integer") or (cur.kind == "Float") or (cur.kind == "Table") or
        (cur.kind == "FunctionLit")
    end
  end
end

--- The kinds of expression whose type the report gives as the value's own.
local REPORTED <const>: {string: boolean} = {
  Name = true, Call = true, MethodCall = true, Field = true, Index = true,
}

function Truthy.typed(types: {integer: Types.Type}): function(e: Ast.Exp): boolean
  return function(e: Ast.Exp): boolean
    if Truthy.never_false(e) then
      return true
    end
    local cur = Ast.peel(e)
    if REPORTED[cur.kind] ~= true then
      return false
    end
    local t = types[cur.id]
    return t ~= nil and Types.present(t) and not Types.may_be_false(t)
  end
end

return Truthy
