--- The modules that only compute: what one that says `--- @computes` in the doc block that opens it may use, so that a
--- reader of untrusted bytes has no file, process or network to misuse.
---
--- Such a module gives values for the values it is given. Its own code reaches no file, descriptor, process, network,
--- clock or environment, and builds no code. Two rules make it so, and each is of the module's own text:
---
--- - It requires, each by `require("m")`, only modules that say `--- @computes` too, and the raw bindings of
---   [`Computes.raw`]. A type import (`local type M = require("m")`) loads nothing, and may name any module.
--- - It uses only the globals of [`Computes.globals`]: `print`, `load`, `collectgarbage`, `package`, `_G`, `_ENV` and
---   whatever else a global names are refused.
---
--- So the claim holds of every module it reaches, with no walk of the graph. It is a claim about code and not a wall:
---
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
  --- The raw bindings of C that only compute, each read for it: nothing its functions call opens, reads or writes a
  --- descriptor, starts a process, or asks the clock or the environment. The random salt that expat takes from the kernel
  --- for its hash tables is the one thing any of them asks of the system. A binding is added when a module that only
  --- computes needs it, by who has read its C. [`internal.cosmic.hash`] is not one: `feed_fd` reads a descriptor.
  mut raw: {string: boolean}

  --- The globals such a module may use.
  mut globals: {string: boolean}

  --- Whether the module `name` only computes, by what it says: `source` is its text, nil for a module that has none
  --- here (a binding, whose declaration says nothing of it, or one nothing holds).
  says: function(name: string, source: string?): boolean

  --- Each place where the module `chunk`, read from `text`, says `--- @computes` and does more, in source order. None
  --- where it does not say it; where a comment past the one that opens the module says it, which holds the module to
  --- nothing, that comment. `computes` tells whether a module it requires only computes.
  places: function(chunk: Ast.Chunk, scoped: Scopes.Scoped, text: string, computes: function(name: string): boolean):
    {SourceParse.Problem}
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

Computes.raw = set({
  "internal.cosmic.bigint", "internal.cosmic.compress", "internal.cosmic.csv", "internal.cosmic.errnos",
  "internal.cosmic.html", "internal.cosmic.json", "internal.cosmic.protobuf", "internal.cosmic.regex", "internal.cosmic.text", "internal.cosmic.xml",
})

Computes.globals = set({
  "assert", "coroutine", "error", "getmetatable", "ipairs", "math", "must", "next", "pairs", "pcall", "rawequal", "rawget",
  "rawlen", "rawset", "select", "setmetatable", "string", "table", "tonumber", "tostring", "type", "utf8", "xpcall",
  "_VERSION",
})

function Computes.says(name: string, source: string?): boolean
  return Computes.raw[name] == true or (source ~= nil and AnalysisSchema.declares_computes(source))
end

--- The refusal of each comment of `chunk` that is the tag, in a module whose opening comment does not hold it.
local function misplaced(chunk: Ast.Chunk): {SourceParse.Problem}
  local out: mut {SourceParse.Problem} = {}
  for at = 1, #chunk.tokens.text do
    for _, comment in ipairs(chunk.tokens.comments[at] or {}) do
      if comment.text:gsub("\r$", "") == tag_line then
        out[#out + 1] = {
          kind = "error", stage = "build", code = "more_than_computes", msg = tag .. " stands outside the comment that opens " ..
            "the module, where it holds the module to nothing", fix = "move the line to the comment at the top of the file",
          y = comment.y, x = comment.x, offset = comment.offset, length = comment.length, removed = false,
        }
      end
    end
  end
  return out
end

function Computes.places(chunk: Ast.Chunk, scoped: Scopes.Scoped, text: string,
                         computes: function(name: string): boolean): {SourceParse.Problem}
  if text:find(tag_line, 1, true) == nil then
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
    elseif node.kind == "Name" then
      local name = used[node.id]
      if name == "require" then
        if called[node.id] ~= true then
          say(node, "`require` is used other than as `require(\"m\")`", "call it as `require(\"m\")`, with the name of a " ..
              "module that only computes")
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
