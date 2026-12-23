--- The modules that only compute: what one that says `--- @computes` in the doc block that opens it may use, so that a
--- reader of untrusted bytes has no file, process or network to misuse.
---
--- Such a module gives values for the values it is given. Its own code reaches no file, descriptor, process, network,
--- clock or environment, and builds no code. Three rules make it so, and each is of the module's own text:
---
--- - It requires, each by `require("m")`, only modules that say `--- @computes` too, and the raw bindings of
---   [`ComputesList.raw`]. A type import (`local type M = require("m")`) may name any module where the name is used as a
---   type alone, which loads nothing; used as a value it is a require.
--- - It calls a method of a record (`r:text()`) only where it requires the record's module: a record's value
---   holds no function, so the compiler has the call reach the module's table.
--- - It uses only the globals of [`Computes.globals`]: `print`, `load`, `collectgarbage`, `package`, `_G`, `_ENV` and
---   whatever else a global names are refused, and so is `math.randomseed`, which sets the random
---   state of the whole program, from the clock where it is given no seed.
---
--- So the claim holds of every module it reaches, with no walk of the graph. It is a claim about code and not a wall:
---
--- - `math.random` draws from a state that Lua seeds, as the program starts, from the time and an address.
--- - A function or an object that a caller passes in does what the caller's code does.
--- - A memory fault in the C below the module (a raw binding, Lua) is not contained by it. What a process may do is
---   held by a sandbox ([`cosmic.sandbox`]).
---
--- A build, a check and a file run alone hold a module to it ([`internal.build.pipeline`]); `cosmic compile`, which
--- writes the Lua of a file whatever its errors are, does not. What a module requires decides the check, so the key of
--- its compile holds which of those only compute ([`internal.build.plans`]' `standing_in`).
local AnalysisSchema = require("internal.build.analysis_schema")
local Ast = require("lang.ast")
local BuildCodes = require("internal.build.build_codes")
local Node = require("internal.build.syntax_node")
local Scopes = require("lang.scopes")
local type SourceParse = require("internal.build.source_parse")

local record Computes
  --- The globals such a module may use.
  mut globals: {string: boolean}

  --- Each place where the module `chunk`, read from `text`, says `--- @computes` and does more, in source order. None
  --- where it does not say it; where a comment past the one that opens the module says it, which holds the module to
  --- nothing, or one spells it another way, that comment. `computes` tells whether a module it requires only computes.
  --- `receivers` gives the module that declares the record each method call of `chunk` takes, by the call's id, where that
  --- is another module than `chunk` ([`Check.Checked`](lang.check)'s `receivers`).
  places: function(chunk: Ast.Chunk, scoped: Scopes.Scoped, text: string, computes: function(name: string): boolean,
    receivers: {integer: string}): {SourceParse.Problem}
end

local tag_line <const> = AnalysisSchema.computes_tag()
local tag <const> = "`" .. tag_line .. "`"

--- `names` as a set.
local function set(names: {string}): {string: boolean}
  local out: mut {string: boolean} = {}
  for _, name in ipairs(names) do
    out[name] = true
  end
  return out
end

Computes.globals = set({
  "assert", "coroutine", "error", "getmetatable", "ipairs", "math", "must", "next", "pairs", "pcall", "rawequal", "rawget",
  "rawlen", "rawset", "select", "setmetatable", "string", "table", "tonumber", "tostring", "type", "utf8", "xpcall",
  "_VERSION",
})

--- The refusal of each comment of `chunk` that is the tag, or is it but for its spelling (`---@computes`, a word or a
--- space after it, `@compute`, a capital), in a module whose opening comment does not hold it: read as no tag, it would hold the module to nothing
--- without a word.
local function misplaced(chunk: Ast.Chunk): {SourceParse.Problem}
  local out: mut {SourceParse.Problem} = {}
  for at = 1, #chunk.tokens.text do
    for _, comment in ipairs(chunk.tokens.comments[at] or {}) do
      local line = comment.text:gsub("\r$", "")
      if line:lower():find("^%-%-+%s*@computes?%f[^%w_]") ~= nil then
        out[#out + 1] = {
          kind = "error", stage = "build", code = "more_than_computes",
          msg = if line == tag_line then tag .. " stands outside the comment that opens the module, where it holds the " ..
              "module to nothing" else "this line is not " .. tag .. ", so it holds the module to nothing" end,
          fix = if line == tag_line then "move the line to the comment at the top of the file" else
            "write " .. tag .. ", with nothing after it, in the comment that opens the module" end,
          y = comment.y, x = comment.x, offset = comment.offset, length = comment.length, removed = false,
        }
      end
    end
  end
  return out
end

function Computes.places(chunk: Ast.Chunk, scoped: Scopes.Scoped, text: string,
                         computes: function(name: string): boolean, receivers: {integer: string}): {SourceParse.Problem}
  if text:find("@[Cc][Oo][Mm][Pp][Uu][Tt][Ee]") == nil then
    return {}
  end
  if not AnalysisSchema.declares_computes(text) then
    return misplaced(chunk)
  end
  local out: mut {SourceParse.Problem} = {}
  local function say(node: Ast.Node, msg: string, fix: string)
    local base = Node.base(node)
    table.insert(out, BuildCodes.problem("more_than_computes", chunk.tokens, base.first, base.last,
      "this module says " .. tag .. ", and " .. msg, fix))
  end
  --- A require of the module `name`, written at `node`.
  local function required(node: Ast.Node, name: string)
    if not computes(name) then
      say(node, "`" .. name .. "` may do more than compute", "take what it gives as a parameter, or move the code that " ..
          "needs it to a module of its own; where `" .. name .. "` only computes too, write " .. tag ..
          " in the comment that opens it")
    end
  end
  -- The uses of a global, by the id of the name; a type's name is in it too, and is no `Name` of the walk below.
  local used: mut {integer: string} = {}
  for name, ids in pairs(scoped.globals) do
    for _, id in ipairs(ids) do
      used[id] = name
    end
  end
  -- The modules it requires, a type import's too: the ones the key of its compile holds the answer of.
  local direct: mut {string: boolean} = {}
  for _, one in ipairs(chunk.requires) do
    direct[one.module] = true
  end
  -- The `math` of each `math.<name>`, which the field answers for.
  local reached: mut {integer: boolean} = {}
  -- The callee of each `require("m")`, which the call answers for.
  local called: mut {integer: boolean} = {}
  Node.walk(chunk, function(node: Ast.Node)
    if node.kind == "Call" then
      local callee, name = node.callee, node.args[1]
      if callee.kind == "Name" and used[callee.id] == "require" and #node.args == 1 and name ~= nil and
          name.kind == "String" then
        called[callee.id] = true
        required(node, name.value)
      end
    elseif node.kind == "Class" then
      if node.schema ~= nil then
        -- A `local schema` requires cosmic.sqlite with no `require` written.
        required(node, "cosmic.sqlite")
      end
    elseif node.kind == "Import" then
      -- Written as a `require` but where the name is used as a type alone ([`Codegen`](lang.codegen)).
      local v = scoped.vars[node.name.id]
      if v == nil or #v.reads > 0 or #v.writes > 0 or #v.type_uses == 0 then
        required(node, node.module)
      end
    elseif node.kind == "MethodCall" then
      local home = receivers[node.id]
      if home ~= nil then
        if direct[home] == true then
          required(node, home)
        else
          say(node, "`" .. node.name .. "` is a function of `" .. home .. "`, which it does not require", "where `" .. home ..
              "` only computes too, require it and give the value a local of its type, or call the function by the module's name")
        end
      end
    elseif node.kind == "Field" and node.object.kind == "Name" and used[node.object.id] == "math" then
      reached[node.object.id] = true
      if node.name == "randomseed" then
        say(node, "`math.randomseed` sets the random state of the whole program, from the clock where no seed is given", "take the random numbers, or the seed, as a parameter")
      end
    elseif node.kind == "Name" then
      local name = used[node.id]
      if name == "require" then
        if called[node.id] ~= true then
          say(node, "`require` is used other than as `require(\"m\")`", "call it as `require(\"m\")`, with the name of a " ..
              "module that only computes")
        end
      elseif name == "math" then
        if reached[node.id] ~= true then
          say(node, "`math` is used other than as `math.<name>`", "name the function of it that is meant")
        end
      elseif name ~= nil and Computes.globals[name] ~= true then
        say(node, "`" .. name .. "` does more than compute", "return the value, or take the function that uses it as a " ..
            "parameter, and leave the rest to the caller")
      end
    end
  end)
  return out
end

return Computes
