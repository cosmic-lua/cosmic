--- What the code generator takes as true of a value ([`lang.codegen`]): the rule that tells an `if` expression whose
--- middle operand is never false, which is written `c and a or b`, from one that needs a function called on the spot.
--- [`Truthy.never_false`] reads the syntax alone, and the driver gives it for every source. [`Truthy.typed`] adds what the
--- checker's type report says of a name, a call, a field and an index, which the build's compile gives a module the
--- checker found no error in ([`internal.build.compile_grammar`]).
local Ast = require("lang.ast")
local Types = require("lang.types")

local record Truthy
  --- Whether `e` can be neither false nor nil, from its syntax alone: a literal that is no `false`, a table, a function,
  --- an arithmetic or concatenation (the language has no metamethod to make one give false), or a parenthesized or cast
  --- one of those. A cast does not make a value truthy: `v as string` is false or nil when `v` is. It is what a middle operand needs for an `if`
  --- expression to be written as `c and a or b`, and what a code generator may take as truthy.
  never_false: function(e: Ast.Exp): boolean

  --- [`never_false`], and also a name, a call, a method call, a field or an index (in parentheses or not) whose type in
  --- `types`, the checker's type report by the id of the node ([`lang.check`]'s [`Checked.types`]), can be neither false nor
  --- nil ([`Types.present`] and not [`Types.may_be_false`]: no `boolean`, `false`, `nil`, `any`, `never`, `invalid` or type
  --- variable is among its members). A cast takes no type from the report, since it is a promise and not a value. The
  --- report is only as true as the check: give it for a module the checker found no error in, as an error a marker holds
  --- may be a value that is nil where its type says it is not. The rule still trusts what other modules declare (the
  --- results of their functions, the fields of their records) and what callers pass: where one of those lies, held by a
  --- marker there, the `if` expression gives its `else` value in place of the nil, and a checked run's boundary checks
  --- ([`lang.boundary_checks`]) are what catch the lie.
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
    local cur: Ast.Node = e
    while (cur.kind == "Paren") do
      cur = cur.inner
    end
    if REPORTED[cur.kind] ~= true then
      return false
    end
    local t = types[cur.id]
    return t ~= nil and Types.present(t) and not Types.may_be_false(t)
  end
end

return Truthy
