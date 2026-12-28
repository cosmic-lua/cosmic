--- Reports declarations a module does not use, after the whole module is checked. This covers names that nothing
--- reads, assigns or (for a type) references (`unused_*`), and names assigned but never read (`unread`).
---
--- Name uses come from the scope builder ([`lang.scopes`]). What a name declares depends on its type from the checker
--- (a local holding a function is a function). A name starting with `_` is exempt. A function read only inside its
--- own body is unused, because a recursive call is not a use.
---
-- TODO: report a test that cannot fail (an `is` whose value already has the tested type), once the checker can tell a
-- value whose type is guaranteed from one whose type is only claimed. Values narrowed through a refused test
-- (`is_on_record` on an `any`), parameters of functions called from untyped code, and keys of a decoded table are
-- typed, but the tests that guard them are live. Until then, "remove the test" would delete the guard.
local Codes = require("lang.check_codes")
local Context = require("lang.check.context")
local Lexer = require("lang.lexer")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local record Unused
  --- Files the errors of the module `ctx` has checked, whose locals all have their types.
  finish: function(ctx: Context.Ctx)
end

--- The code of an unused name, by what it declares.
local UNUSED <const>: {string: Codes.Code} = {
  variable = "unused_variable", argument = "unused_argument", ["function"] = "unused_function", type = "unused_type",
}

--- What the binding `v`, of the type `t`, declares.
local function declares_of(v: Scopes.Var, t: Types.Type?): string
  local kind = v.kind
  if kind == "param" then
    return "argument"
  elseif kind == "function" then
    return "function"
  elseif kind == "record" or kind == "interface" or kind == "class" or kind == "enum" or kind == "alias" or
      kind == "import" or kind == "integer_enum" then
    return "type"
  elseif t ~= nil and t.tag == "fn" then
    return "function"
  elseif t ~= nil and t.tag == "named" and t.value then
    return "type"
  end
  return "variable"
end

--- Returns the number of reads of `v` outside the body of the function it names (all reads for a variable).
local function outside_reads(v: Scopes.Var): integer
  local reads = #v.reads
  local own = v.fn
  if own == nil then
    return reads
  end
  for _, c in ipairs(v.captures) do
    if c.fn == own then
      reads = reads - #c.uses
    end
  end
  return reads
end

--- Files the error `code` at the token that declares `v`.
local function file(ctx: Context.Ctx, v: Scopes.Var, code: Codes.Code, msg: string, fix: string)
  if ctx.tokens.text[v.declared] == nil then
    return
  end
  local at = Lexer.span(ctx.tokens, v.declared, v.declared)
  table.insert(ctx.errors, {
    filename = ctx.filename, code = code, msg = msg, fix = fix, y = at.y, x = at.x, offset = at.offset, length = at.length, types = {},
  })
end

function Unused.finish(ctx: Context.Ctx)
  for _, v in ipairs(ctx.scoped.list) do
    local name = v.name
    if name ~= "" and not v.exported and not v.nested and name:sub(1, 1) ~= "_" and name ~= "self" and
        v.kind ~= "typeparam" and outside_reads(v) == 0 then
      local t = ctx.vars[v.id]
      local declares = declares_of(v, t)
      if #v.writes > 0 then
        local shown = if t ~= nil then " (of type " .. Types.display(t, {}) .. ")" else "" end
        file(ctx, v, "unread", declares .. " " .. name .. shown .. " is never read",
          "read " .. name .. " where its value is wanted, or remove it and the assignments to it")
      elseif #v.type_uses == 0 then
        local discard = ctx.discards[v.id]
        file(ctx, v, UNUSED[declares] or "unused_variable", "unused " .. declares .. " " .. name,
          if declares == "function" then "remove it, or return it from the module if other files call it" elseif
            declares == "type" then "remove it, or use it in the signature or annotation it was meant for" elseif
            discard ~= nil then "test it, or discard what the call returned on purpose: `" .. discard .. "`" else
            "name it `_` or `_" .. name .. "` to say it is meant to be unused, or remove it" end)
      end
    end
  end
end

return Unused
