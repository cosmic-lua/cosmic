--- What an entry point returns ([`Declarations.Input.entry`]), held to the call a run makes of it: with the command line's
--- words, `{string}`, and with what it returns read as the exit code.

local Ast = require("lang.ast")
local Generics = require("lang.generics")
local Relation = require("lang.relation")
local Types = require("lang.types")
local Calls = require("lang.check.calls")
local Context = require("lang.check.context")
local Fields = require("lang.check.fields")
local Lookup = require("lang.check.members")
local Naming = require("lang.check.naming")
local type Type = Types.Type
local type Fn = Types.Fn
local type Ctx = Context.Ctx
local below = Context.below
local report = Naming.report
local tq = Context.tq

local record Entry
end

--- The function `f` as a call of it with the words infers it: `f` itself where it is not generic, else its instance, a type
--- parameter the words say nothing of standing for no type. Nil where no type parameter can be what the words want of it.
local function called(ctx: Ctx, f: Fn): Fn?
  if #f.tparams == 0 then
    return f
  end
  local store = ctx.store
  local solver = Generics.new(store, f, Calls.hooks(ctx))
  local first = f.params[1]
  local wanted = if first ~= nil then first.type else f.rest end
  if wanted ~= nil then
    -- A program is given an array of its own.
    Generics.match(solver, wanted, store:array(store.string, true), "into", 1)
  end
  if #solver.conflicts > 0 then
    return nil
  end
  local given: mut {Type} = {}
  for i, tp in ipairs(f.tparams) do
    local held = Generics.value(solver, i) or ctx.invalid
    for _, bound in ipairs(tp.bounds or {}) do
      if held.tag ~= "invalid" and not below(ctx, held, bound) then
        return nil
      end
    end
    given[#given + 1] = held
  end
  return Relation.specialize(store, f, given)
end

--- Whether a call of `f` with the words is one it takes.
local function takes_words(ctx: Ctx, f: Fn): boolean
  local store = ctx.store
  local words = store:array(store.string)
  local first = f.params[1]
  if first == nil then
    local rest = f.rest
    return rest == nil or rest == store.any or below(ctx, words, rest)
  end
  for i = 2, #f.params do
    if assert(f.params[i]).omittable ~= true then
      return false
    end
  end
  local wanted = first.type
  -- An array of `any` takes the words whatever the variance of a view of an array.
  return wanted == store.any or (wanted.tag == "array" and wanted.element == store.any) or below(ctx, words, wanted) or
    below(ctx, store:array(store.string, true), wanted) or below(ctx, store:map(store.integer, store.string), wanted)
end

--- Holds the function `overloads`, which `what` names, to the call: the first overload that takes the words is the one
--- called, and what it returns is read. `fix` says how to declare it.
local function hold(ctx: Ctx, node: Ast.Exp, overloads: {Type}, what: string, fix: string)
  local store = ctx.store
  local first = overloads[1]
  if first == nil then
    return
  end
  for _, each in ipairs(overloads) do
    if each.tag ~= "fn" then
      return
    end
    local f = called(ctx, each)
    if f ~= nil and takes_words(ctx, f) then
      local status = store:optional(store:union({ store.number, store.string }))
      for _, alt in ipairs(f.rets) do
        local code = alt.items[1] or alt.tail
        if code ~= nil and code ~= store.any and not below(ctx, code, status) then
          report(ctx, "entry_signature", node, what .. " is " .. tq(ctx, each) .. ", which answers " .. tq(ctx, code) ..
              " where the run reads an exit code", "return an `integer` from 0 to 255, or nothing")
          return
        end
      end
      return
    end
  end
  report(ctx, "entry_signature", node, what .. " is " .. tq(ctx, first) ..
      (if #overloads > 1 then " and " .. tostring(#overloads - 1) .. " more overloads, none of which can" else ", which cannot" end) ..
      " take the command line's words, `{string}`", fix .. ", or take no parameters")
end

--- Reports the value `node`, of type `got`, that an entry point returns, where the run would refuse it: cmd/cosmic/dispatch.tl's
--- `run` calls a function, or a record's `main`, with the command line's words, and reads what it returns as the exit code
--- (internal/build/exit_status.tl: nil, a whole number or text naming one); a built program's main module must be a
--- function (core/main.c). Of a value that may be one of several (`A | B`), each is held.
function Entry.returned(ctx: Ctx, node: Ast.Exp, got: Type)
  local store = ctx.store
  local program = ctx.input.module:match("^cmd%.[^.]+%.main$") ~= nil
  -- A file run alone that returns nil is a run that calls nothing; a built program refuses one.
  local value = if program then got else store:non_nil(got) end
  if value.tag == "fn" then
    hold(ctx, node, { value }, "the function this entry point returns", "declare it `function(argv: {string}): integer`")
  elseif program then
    report(ctx, "entry_signature", node, "a built program calls its main module, and this returns " .. tq(ctx, got) ..
        ", which is no function", "return the function `function(argv: {string}): integer`")
  else
    local before = #ctx.errors
    for _, member in ipairs(Context.members_of(store, value)) do
      -- One mistake is one error: the first member the run would refuse is named.
      if #ctx.errors == before and member.tag == "fn" then
        hold(ctx, node, { member }, "a function this entry point returns", "declare it `function(argv: {string}): integer`")
      elseif #ctx.errors == before and member.tag == "named" then
        local overloads: mut {Type} = {}
        for _, m in ipairs(Fields.member_types(ctx, member, "main") or {}) do
          overloads[#overloads + 1] = store:non_nil(Lookup.put_in(ctx, member, m.type))
        end
        hold(ctx, node, overloads, "the `main` of the record this entry point returns",
          "declare `main` a field of type `function(argv: {string}): integer`, not a method")
      end
    end
  end
end

return Entry
