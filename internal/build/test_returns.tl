--- Finds early returns in tests, which [`internal.build.tree_checks.tests`]'s `test_returns` rejects. A test that
--- cannot check its subject on the current host declares `requires` or calls `Test.skip(reason)` (doc/testing.md,
--- "skipping"), because a bare `return` passes without checking anything and keeps a verdict that stands on a host
--- where it never ran.
---
--- Inspects the checker's AST ([`lang.ast`]), checking only statements directly in the body of a top-level
--- `local function test_*`. Reports `if <condition> then return end` (one arm, no `else`, containing only a bare
--- `return`) and any bare `return` that does not follow a [`Test.skip`] call (the idiom for a platform that is not
--- the test's). A `return` deeper in the test, in a branch that also asserts, or in a loop, callback or helper is not
--- a skip and is ignored.
local Ast = require("lang.ast")
local TestNames = require("lang.test_names")
local Node = require("lang.syntax_node")

local record TestReturns
  --- Returns every early return of a test in `chunk` ([`Node.parse`]) as `{line, test, shape}` entries in source
  --- order: the line of the `return`, the test name, and either `if ... then return end` or `return`.
  of_chunk: function(chunk: Ast.Chunk): {{string}}
end

--- Returns true if `stat` is a call to [`Test.skip`].
local function is_skip(stat: Ast.Stat): boolean
  if stat.kind ~= "CallStat" then return false end
  local call = stat.call
  if call.kind ~= "Call" then return false end
  local callee = call.callee
  return callee.kind == "Field" and callee.name == "skip" and callee.object.kind == "Name" and
    callee.object.text == "Test"
end

--- Returns true if `stat` is a `return` with no values.
local function is_bare_return(stat: Ast.Stat): boolean
  return stat.kind == "Return" and #stat.values == 0
end

--- Returns the shape of `stat` if it is an early return (`if ... then return end` or a bare `return`), or nil
--- otherwise. `before` is the statement preceding `stat`, if any.
local function early(stat: Ast.Stat, before: Ast.Stat?): string?
  if stat.kind == "If" then
    if #stat.arms == 1 and stat.else_body == nil then
      local arm = stat.arms[1]
      if #arm.body.stats == 1 and is_bare_return(assert(arm.body.stats[1])) then
        return "if ... then return end"
      end
    end
    return nil
  end
  if is_bare_return(stat) and not (before ~= nil and is_skip(before)) then return "return" end
  return nil
end

function TestReturns.of_chunk(chunk: Ast.Chunk): {{string}}
  local sites: mut {{string}} = {}
  for _, top in ipairs(chunk.body.stats) do
    if top.kind == "LocalFunction" and TestNames.called(top.name.name) then
      local before: Ast.Stat? = nil
      for _, stat in ipairs(top.fn.body.stats) do
        local shape = early(stat, before)
        if shape ~= nil then
          table.insert(sites, { tostring(Node.span(chunk, stat).y), top.name.name, shape })
        end
        before = stat
      end
    end
  end
  return sites
end

return TestReturns
