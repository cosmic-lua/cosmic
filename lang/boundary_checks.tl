--- Generates the `__cosmic_tc` calls that check typed boundaries from [`lang.check`] ([`Check.Checked.boundaries`])
--- at run time. Callers pass these as `checks` to [`lang.codegen`].
---
--- A function with typed parameters begins, on the line of its closing `)` (which shifts no lines), with
---
--- ```text
--- if _ENV.__cosmic_tc and (<mismatch>) then _ENV.__cosmic_tc(2, "p;<file>:<line>;<function>;<name>=<kinds>;...", <name>, ...) end
--- ```
---
--- Here `<mismatch>` is true for any value the hook would record. Each parameter is tested against its kinds inline
--- (`_ENV.__cosmic_ty(x) ~= "table"`, `_ENV.__cosmic_mt(x) ~= "integer"`, `x ~= nil`). Tests for one parameter's
--- kinds are joined by `and`, and tests across parameters by `or`. A call whose values all match costs only a few
--- comparisons and avoids calling the hook on every entry of a hot function. The spec is a literal, read only on a
--- mismatch.
---
--- `__cosmic_ty` and `__cosmic_mt` are `type` and `math.type`, defined alongside the hook by `install_checks` in
--- [`internal.build.test_worker`], so a program's own `type` (such as a parameter of that name) cannot shadow them.
--- Each hook is read as a field of `_ENV`, a name no program may declare. A local with a hook's name therefore cannot
--- hide it, and in Lua this is equivalent to a bare global.
---
--- In the spec, `<line>` is the line the function begins on, and `<kinds>` is the Lua kinds the parameter's type
--- admits, joined by "|" (`spec` in [`lang.boundaries`]). The hook (defined by `install_checks` in
--- [`internal.build.test_worker`] for a checked run) returns nothing. It records a mismatched value as a violation
--- naming the caller's line, and the function continues; for a parameter declared under "cosmic/" or
--- "internal/cosmic/", it raises instead. The check is its own statement rather than a wrapper, so the body stays as
--- written and a tail call stays a tail call. When no hook is defined (a process a test starts, or a library the
--- worker loads before installing its hook), testing `__cosmic_tc` skips the call.
---
--- Parameters whose type does not constrain the value (`any`, a type variable), variadic parameters, and `self` are
--- omitted. If no parameters remain, no check statement is emitted.
---
--- When every table a type admits is an instance of a class (from any module), parameters, `return` values, fields
--- and locals are checked against that class (`classes` in [`Boundaries.Kinds`]). Because code cannot reference
--- another module's class table directly, each module registers its top-level classes with the run after each class
--- declaration:
---
--- ```text
--- if _ENV.__cosmic_tc then _ENV.__cosmic_cl[C] = "<module>.C" end
--- ```
---
--- A check then looks up the class name via the value's metatable (`@x`, which `__metatable` cannot hide) instead of
--- testing for "table": `_ENV.__cosmic_cl[@x] ~= "<module>.C"`, with "class <module>.C" in the spec's kinds. A class
--- whose module loaded before the worker defined the hooks has no registered name, so the hook admits any table whose
--- metatable has no name.
---
--- A `return` in a function with a declared return list checks the returned values ([`Check.Boundary`] with role
--- "return"). Values up to the last checked position are bound to locals first, on their original lines:
---
--- ```text
--- do local __cosmic_r1, __cosmic_r2 = <value 1>, <value 2> if _ENV.__cosmic_tc and (<mismatch>) then
---   _ENV.__cosmic_tc(2, "r;<file>:<line>;<function>;<kinds 1>;<kinds 2>", __cosmic_r1, __cosmic_r2) end
---   return __cosmic_r1, __cosmic_r2, <the values after> end
--- ```
---
--- Here `<line>` is the line of the `return`, and an unchecked position is "-". A final expression that may return
--- multiple values (a call or `...`) is never bound, so `return f(x)` stays a tail call; when `f` is typed, it is
--- checked at `f`'s own `return`.
---
--- A single-line assignment that writes a field of a record, class or interface (a [`Check.Boundary`] with role
--- "field") binds the indexed objects (in order, before the values, matching Lua's evaluation order) and every value
--- that has a target, checks each field's value, and then assigns:
---
--- ```text
--- do local __cosmic_o1 = <object> local __cosmic_f1, __cosmic_f2 = <values> if _ENV.__cosmic_tc and (<mismatch>) then
---   _ENV.__cosmic_tc(2, "f;<file>:<line>;R.f;<kinds>", __cosmic_f1) end __cosmic_o1["f"], x = __cosmic_f1, __cosmic_f2 end
--- ```
---
--- One check statement is emitted for each checked field. The `local` binds as many values as the original targets
--- would.
---
--- A `local` statement whose variables have declared types, or receive what a Lua library function returns (a
--- [`Check.Boundary`] with role "local"), is followed on its last line by
---
--- ```text
--- if _ENV.__cosmic_tc and (<mismatch>) then _ENV.__cosmic_tc(2, "l;<file>:<line>;;<name>=<kinds>;...", <name>, ...) end
--- ```
local Boundaries = require("lang.boundaries")
local Check = require("lang.check")
local Lexer = require("lang.lexer")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local record BoundaryChecks
  --- The check for a `return`: how many values are bound to locals (`__cosmic_r1` and up) and the check statement
  --- that reads those locals.
  record Bound
    count: integer
    statement: string
  end

  --- Returns a Lua expression that is true when `name` is none of `kinds`. It matches every value the worker's hook
  --- records as a violation, plus any table whose metatable has no registered name (which the hook admits).
  mismatch: function(name: string, kinds: Boundaries.Kinds): string

  --- Returns the statement that checks a function's parameters, placed `at` the line the function begins on in
  --- `file`. `rows` holds all rows of one function, by `param`. Returns nil when no parameter is checked. Checks the
  --- locals of one `local` statement the same way, with `tag` "l" in place of "p".
  statement: function(rows: {Check.Boundary}, file: string, line: integer, tag: string): string?

  --- Returns the check for a `return` at `line` of `file`, or nil when no value is checked. `rows` holds all rows of
  --- that `return`, by `param`. `hidden` prefixes the local names that hold the values (`<hidden>r1` on).
  returned: function(rows: {Check.Boundary}, file: string, line: integer, hidden: string): Bound?

  --- Returns the statement that checks the fields of an assignment at `line` of `file`, or nil when no field is
  --- checked. `rows` holds all rows of that assignment, by `param`. `hidden` prefixes the local names that hold the
  --- values (`<hidden>f1` on).
  written: function(rows: {Check.Boundary}, file: string, line: integer, hidden: string): string?

  --- The checks of a module: the `checks`, `returns` and `fields` of [`lang.codegen`]'s `generate`.
  record Checks
    --- The statement of every function that checks its parameters, by the id of the function's node.
    functions: {integer: string}
    --- The check of every `return` that checks its values, by the id of its node.
    returns: {integer: Bound}
    --- The statement that checks the fields an assignment writes, by the id of its node. It reads `__cosmic_f<n>`,
    --- the value bound for the target at position n. This map also holds checks for `local` statements, which read
    --- the locals, and statements after a `class`, which name the class to the run.
    fields: {integer: string}
  end

  --- Returns the checks for `boundaries`, the boundaries of a module in `file` with names `scoped`. Locals that the
  --- checks read follow [`lang.codegen`]'s naming: `__cosmic_r1`, or a longer prefix if the module uses a name that
  --- starts with it. `decls` maps statement ids to the module's declarations ([`Declarations.Lowered`]'s `decls`).
  --- Without `decls`, no class is named to the run.
  of: function(boundaries: {Check.Boundary}, file: string, scoped: Scopes.Scoped,
               decls?: {integer: Types.Decl}): Checks
end

local quoted = Lexer.lua_string

--- Formats a field for the worker's spec. The spec is split on ";", so no field may contain ";".
local function field(text: string): string
  return (text:gsub(";", ","))
end

local function among(list: {string}, word: string): boolean
  for _, each in ipairs(list) do
    if each == word then
      return true
    end
  end
  return false
end

--- Returns `n` as Lua text that reads back as that integer. The most negative integer cannot be written as a literal
--- because its digits overflow without the sign.
local function literal(n: integer): string
  if n == math.mininteger then
    return "(" .. tostring(n + 1) .. " - 1)"
  end
  return tostring(n)
end

--- Returns the Lua test that the integer `name` is not in the sorted list `integers`. When they form a contiguous
--- range, it is a range check, which takes two comparisons regardless of enum size.
local function outside(name: string, integers: {integer}): string
  local low, high = integers[1], integers[#integers]
  if low == nil or high == nil then
    return "true"
  end
  if low + (#integers - 1) == high then
    if low == high then
      return name .. " ~= " .. literal(low)
    end
    return name .. " < " .. literal(low) .. " or " .. name .. " > " .. literal(high)
  end
  local tests: mut {string} = {}
  for _, n in ipairs(integers) do
    tests[#tests + 1] = name .. " ~= " .. literal(n)
  end
  return table.concat(tests, " and ")
end

--- Returns the Lua test that `name` is none of `kinds`. `_ENV.__cosmic_ty` and `_ENV.__cosmic_mt` hold the worker's
--- saved `type` and `math.type`, so a program local such as a parameter named `type` cannot shadow them.
function BoundaryChecks.mismatch(name: string, kinds: Boundaries.Kinds): string
  local list, integers, classes = kinds.list, kinds.integers, kinds.classes
  local tests: mut {string} = {}
  -- A nil is the cheapest to rule out: it comes first.
  if among(list, "nil") then
    tests[1] = name .. " ~= nil"
  end
  for _, kind in ipairs(list) do
    if kind == "nil" then
      -- Tested already.
    elseif kind == "integer" and integers ~= nil then
      tests[#tests + 1] = "(_ENV.__cosmic_mt(" .. name .. ') ~= "integer" or ' .. outside(name, integers) .. ")"
    elseif kind == "integer" then
      tests[#tests + 1] = "_ENV.__cosmic_mt(" .. name .. ') ~= "integer"'
    elseif kind == "table" and classes ~= nil then
      for _, class in ipairs(classes) do
        tests[#tests + 1] = "_ENV.__cosmic_cl[@" .. name .. "] ~= " .. quoted(Boundaries.class_name(class))
      end
    else
      tests[#tests + 1] = "_ENV.__cosmic_ty(" .. name .. ') ~= "' .. kind .. '"'
    end
  end
  if #tests == 0 then
    return "true"
  end
  local joined = table.concat(tests, " and ")
  if #tests == 1 then
    return joined
  end
  return "(" .. joined .. ")"
end

function BoundaryChecks.statement(rows: {Check.Boundary}, file: string, line: integer, tag: string): string?
  local first = rows[1]
  if first == nil then
    return nil
  end
  local head = tag .. ";" .. field(file) .. ":" .. tostring(line) .. ";" .. field(first.owner)
  local spec: mut {string} = { head }
  local names: mut {string} = {}
  local tests: mut {string} = {}
  -- When two parameters share a name (such as `_`), the name refers to the later one in the body, so the earlier one
  -- cannot be passed on by name.
  local given: mut {string: integer} = {}
  for _, row in ipairs(rows) do
    given[row.name] = (given[row.name] or 0) + 1
  end
  for _, row in ipairs(rows) do
    local kinds = Boundaries.kinds(row.type)
    if kinds ~= nil and given[row.name] == 1 then
      if row.optional and not among(kinds.list, "nil") then
        local list: mut {string} = {}
        for _, each in ipairs(kinds.list) do
          list[#list + 1] = each
        end
        list[#list + 1] = "nil"
        kinds = { list = list, strings = kinds.strings, integers = kinds.integers, classes = kinds.classes }
      end
      spec[#spec + 1] = row.name .. "=" .. Boundaries.spec(kinds)
      names[#names + 1] = row.name
      tests[#tests + 1] = BoundaryChecks.mismatch(row.name, kinds)
    end
  end
  if #names == 0 then
    return nil
  end
  local joined = table.concat(tests, " or ")
  if #tests > 1 then
    joined = "(" .. joined .. ")"
  end
  return "if _ENV.__cosmic_tc and " .. joined .. " then _ENV.__cosmic_tc(2, " .. quoted(table.concat(spec, ";")) .. ", " ..
    table.concat(names, ", ") .. ") end"
end

function BoundaryChecks.returned(rows: {Check.Boundary}, file: string, line: integer, hidden: string): BoundaryChecks.Bound?
  local first = rows[1]
  if first == nil then
    return nil
  end
  local declared: mut {integer: string} = {}
  local tests: mut {string} = {}
  local count = 0
  for _, row in ipairs(rows) do
    local kinds = Boundaries.kinds(row.type)
    if kinds ~= nil then
      declared[row.param] = Boundaries.spec(kinds)
      tests[#tests + 1] = BoundaryChecks.mismatch(hidden .. "r" .. tostring(row.param), kinds)
      count = math.max(count, row.param)
    end
  end
  if count == 0 then
    return nil
  end
  local spec: mut {string} = { "r", field(file) .. ":" .. tostring(line), field(first.owner) }
  local names: mut {string} = {}
  for position = 1, count do
    spec[#spec + 1] = declared[position] or "-"
    names[position] = hidden .. "r" .. tostring(position)
  end
  local joined = table.concat(tests, " or ")
  if #tests > 1 then
    joined = "(" .. joined .. ")"
  end
  return { count = count, statement = "if _ENV.__cosmic_tc and " .. joined .. " then _ENV.__cosmic_tc(2, " ..
      quoted(table.concat(spec, ";")) .. ", " .. table.concat(names, ", ") .. ") end" }
end

function BoundaryChecks.written(rows: {Check.Boundary}, file: string, line: integer, hidden: string): string?
  local statements: mut {string} = {}
  for _, row in ipairs(rows) do
    local kinds = Boundaries.kinds(row.type)
    if kinds ~= nil then
      local name = hidden .. "f" .. tostring(row.param)
      local spec = "f;" .. field(file) .. ":" .. tostring(line) .. ";" .. field(row.name) .. ";" .. Boundaries.spec(kinds)
      statements[#statements + 1] = "if _ENV.__cosmic_tc and " .. BoundaryChecks.mismatch(name, kinds) ..
        " then _ENV.__cosmic_tc(2, " .. quoted(spec) .. ", " .. name .. ") end"
    end
  end
  if #statements == 0 then
    return nil
  end
  return table.concat(statements, " ")
end

--- Adds statements to `fields` that name each class of `decls` to the run, by the id of its `class` statement. A
--- `schema` is skipped because its values are database handles, which no check holds to a class. A class declared in
--- a block (whose module is `<module>@<id>`) is also skipped. The checker takes no literal of such a class, and the
--- run would keep its table and what its methods hold each time the block ran.
local function name_classes(fields: mut {integer: string}, decls: {integer: Types.Decl})
  for id, decl in pairs(decls) do
    local body = decl.body
    if decl.kind == "class" and #decl.names == 1 and decl.module:find("@", 1, true) == nil and
        (body == nil or body.schema == nil) then
      fields[id] = "if _ENV.__cosmic_tc then _ENV.__cosmic_cl[" .. decl.name .. "] = " ..
        quoted(Boundaries.class_name(decl)) .. " end"
    end
  end
end

function BoundaryChecks.of(boundaries: {Check.Boundary}, file: string, scoped: Scopes.Scoped,
                           decls?: {integer: Types.Decl}): BoundaryChecks.Checks
  local hidden = Scopes.unused_name(scoped, "__cosmic_")
  -- The rows of one function or `return` are together: the list is in the order of `at`, then of the node, then of the
  -- position.
  local groups: mut {mut {Check.Boundary}} = {}
  local last = -1
  for _, row in ipairs(boundaries) do
    if row.id ~= last then
      groups[#groups + 1] = {}
      last = row.id
    end
    local group = groups[#groups]
    if group ~= nil then
      group[#group + 1] = row
    end
  end
  local checks: mut {integer: string} = {}
  local returns: mut {integer: BoundaryChecks.Bound} = {}
  local fields: mut {integer: string} = {}
  if decls ~= nil then
    name_classes(fields, decls)
  end
  for _, group in ipairs(groups) do
    local first = group[1]
    if first ~= nil then
      local line = first.y
      if first.role == "field" then
        local written = BoundaryChecks.written(group, file, line, hidden)
        if written ~= nil then
          fields[first.id] = written
        end
      elseif first.role == "return" then
        local written = BoundaryChecks.returned(group, file, line, hidden)
        if written ~= nil then
          returns[first.id] = written
        end
      elseif first.role == "local" then
        local written = BoundaryChecks.statement(group, file, line, "l")
        if written ~= nil then
          fields[first.id] = written
        end
      else
        local written = BoundaryChecks.statement(group, file, line, "p")
        if written ~= nil then
          checks[first.id] = written
        end
      end
    end
  end
  return { functions = checks, returns = returns, fields = fields }
end

return BoundaryChecks
