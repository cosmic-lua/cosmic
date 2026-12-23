--- The calls of `__cosmic_tc` that check at run time what [`lang.check`] listed as a typed boundary
--- ([`Check.Checked.boundaries`]): the `checks` a caller of [`lang.codegen`] gives as its argument. A function with typed
--- parameters begins, on the line of the `)` of its parameters (which moves none), with
---
--- ```text
--- if _ENV.__cosmic_tc and (<mismatch>) then _ENV.__cosmic_tc(2, "p;<file>:<line>;<function>;<name>=<kinds>;...", <name>, ...) end
--- ```
---
--- where `<mismatch>` is true of a value the hook would record: a parameter is tested by its kinds on the spot (`_ENV.__cosmic_ty(x)
--- ~= "table"`, `_ENV.__cosmic_mt(x) ~= "integer"`, `x ~= nil`; the tests of a parameter's kinds joined by `and`, those of the
--- parameters by `or`), so that a call whose values all fit costs a few comparisons and no call of the hook, which a hot
--- function would otherwise pay at every entry. The spec is a literal, read only on a mismatch. `__cosmic_ty` and
--- `__cosmic_mt` are `type` and `math.type`, which [`internal.build.test_worker`]'s `install_checks` defines with the hook: a program's
--- own `type` (a parameter of that name) cannot stand in their place. Each hook is read as a field of `_ENV`, a name no
--- program may declare, so a local that has the name of a hook hides none; the Lua is that of a bare global.
---
--- where `<line>` is the line the function begins on and `<kinds>` the kinds of Lua value its parameter's type admits,
--- joined by "|" ([`lang.boundaries`]'s `spec`). The hook ([`internal.build.test_worker`]'s `install_checks` defines one for a checked
--- run) returns nothing: it records a value of another kind as a violation that names the caller's line, and the function
--- runs on, except for a parameter declared under "cosmic/" or "internal/cosmic/", where it raises there. A statement of its own, not a
--- wrapper, so that the body is as it was written: a tail call stays a tail call. Where no hook is defined (a process a test
--- starts, a library the worker loads before it installs its own) the test of `__cosmic_tc` skips the call.
---
--- A parameter is left out where its type says nothing of its value (`any`, a type variable), and so are the variadic
--- one and `self`; a function with none left has no statement.
---
--- Where every table a type admits is an instance of a class, whichever module declares it, the values of a parameter, a
--- `return`, a field and a local are held to the class ([`Boundaries.Kinds`]'s `classes`). The code cannot name the table
--- of another module's class, so a module names each class of its top level to the run, after the statement of the class:
---
--- ```text
--- if _ENV.__cosmic_tc then _ENV.__cosmic_cl[C] = "<module>.C" end
--- ```
---
--- and a check reads the name by the metatable of the value (`@x`, which no `__metatable` hides) in place of the kind
--- "table": `_ENV.__cosmic_cl[@x] ~= "<module>.C"`, with "class <module>.C" among the kinds of the spec. A class whose module
--- loaded before the worker defined the hooks has no name there: the hook admits a table of a metatable with no name.
---
--- A `return` of a function whose return list the program writes checks the values it gives ([`Check.Boundary`] of role
--- "return"): the values up to the last one checked are bound to locals first, on the lines they are on, and
---
--- ```text
--- do local __cosmic_r1, __cosmic_r2 = <value 1>, <value 2> if _ENV.__cosmic_tc and (<mismatch>) then
---   _ENV.__cosmic_tc(2, "r;<file>:<line>;<function>;<kinds 1>;<kinds 2>", __cosmic_r1, __cosmic_r2) end
---   return __cosmic_r1, __cosmic_r2, <the values after> end
--- ```
---
--- where `<line>` is the line of the `return` and a position not checked is "-". A last value that may give several (a call,
--- `...`) is never bound, so `return f(x)` stays a tail call and is checked, where `f` is typed, at `f`'s own `return`.
---
--- An assignment on one line that writes a field of a record, class or interface (a [`Check.Boundary`] of role "field")
--- binds what its targets index (in order, before the values, as Lua evaluates them) and every value it has a target for,
--- checks each field's, and then assigns:
---
--- ```text
--- do local __cosmic_o1 = <object> local __cosmic_f1, __cosmic_f2 = <values> if _ENV.__cosmic_tc and (<mismatch>) then
---   _ENV.__cosmic_tc(2, "f;<file>:<line>;R.f;<kinds>", __cosmic_f1) end __cosmic_o1["f"], x = __cosmic_f1, __cosmic_f2 end
--- ```
---
--- with a statement for each field checked. A local takes the values as the targets would, so as many are given.
---
--- A `local` statement whose names declare their types, or take what a function of the Lua library returns (a
--- [`Check.Boundary`] of role "local"), is followed on its last line by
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
  --- The check of a `return`: how many of its values are bound to locals (`__cosmic_r1` on) and the statement that checks
  --- them, which reads those locals.
  record Bound
    count: integer
    statement: string
  end

  --- The Lua test that the value of the variable `name` is none of `kinds`: true of exactly the values the worker's hook
  --- records as a violation of them, and of a table whose metatable the run has no name for, which the hook admits.
  mismatch: function(name: string, kinds: Boundaries.Kinds): string

  --- The statement that checks the parameters of the function whose parameters are `rows` (all the rows of one function,
  --- by `param`), placed `at` the line the function begins on of the file `file`; nil where no parameter is checked. The
  --- locals of one `local` statement are checked alike, with `tag` "l" in place of "p".
  statement: function(rows: {Check.Boundary}, file: string, line: integer, tag: string): string?

  --- The check of the `return` whose checked values are `rows` (all the rows of one `return`, by `param`), on the line
  --- `line` of the file `file`; nil where no value is checked. `hidden` begins the names of the locals that hold the values
  --- (`<hidden>r1` on).
  returned: function(rows: {Check.Boundary}, file: string, line: integer, hidden: string): Bound?

  --- The statement that checks the fields of the assignment whose checked fields are `rows` (all the rows of one
  --- assignment, by `param`), on the line `line` of the file `file`; nil where no field is checked. `hidden` begins the
  --- names of the locals that hold the values (`<hidden>f1` on).
  written: function(rows: {Check.Boundary}, file: string, line: integer, hidden: string): string?

  --- The checks of a module: the `checks`, `returns` and `fields` of [`lang.codegen`]'s `generate`.
  record Checks
    --- The statement of every function that checks its parameters, by the id of the function's node.
    functions: {integer: string}
    --- The check of every `return` that checks its values, by the id of its node.
    returns: {integer: Bound}
    --- The statement that checks the fields an assignment writes, by the id of its node: it reads `__cosmic_f<n>`, the
    --- value bound for the target at position n. That of a `local` statement is here too, which reads the locals,
    --- and what follows a `class`, which names it to the run.
    fields: {integer: string}
  end

  --- The checks of `boundaries`, the boundaries of a module in the file `file` whose names are `scoped`. A local the checks
  --- read is named as [`lang.codegen`] names it: `__cosmic_r1`, or a longer name where the module uses one that begins so.
  --- `decls` are what the module declares, by the id of the statement ([`Declarations.Lowered`]'s `decls`): without them
  --- the run is told the name of no class.
  of: function(boundaries: {Check.Boundary}, file: string, scoped: Scopes.Scoped,
               decls?: {integer: Types.Decl}): Checks
end

local quoted = Lexer.lua_string

--- A field of the worker's spec: it is split at ";", so none may hold one.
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

--- The Lua test that the integer `name` is none of `integers`, sorted: a range where they follow each other with no gap,
--- which costs two comparisons however many members an enum has.
--- An integer as Lua text that reads back as that integer: the most negative one is no literal, since its digits
--- without the sign overflow.
local function literal(n: integer): string
  if n == math.mininteger then
    return "(" .. tostring(n + 1) .. " - 1)"
  end
  return tostring(n)
end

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

--- The test of the kinds `name` may have. `_ENV.__cosmic_ty` and `_ENV.__cosmic_mt` are the worker's `type` and `math.type`
--- as it took them, which no local of the program (a parameter named `type`) can shadow.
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
  -- A name given to two of them (`_`) is the later one in the body: the earlier cannot be passed on by name.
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

--- Adds to `fields` what names each class of `decls` to the run, by the id of its `class` statement. A `schema` is left
--- out: its values are handles of the database, which no check holds to a class. So is a class declared in a block, whose
--- module is written `<module>@<id>`: the checker takes no literal of one, and the run would keep a table of it, and what
--- its methods hold, for each time the block ran.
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
