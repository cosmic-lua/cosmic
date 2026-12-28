--- Resolves `Load.file_of("Parts.View")` where a module is compiled: the call names a type, and this puts after the name
--- what the type is to another file, and what makes it the type of the call.
---
--- What goes in is two arguments. The first is the Teal that binds the names of the type in a file of its own
--- (`local type Parts = require("lib.parts") `), which [`internal.build.loading`] checks a loaded file's value with. The second is a
--- function from the type to itself, which the checker types as any other code, so the call's result has the type that the
--- text says, and a text that is no type is refused there.
local Ast = require("lang.ast")
local Driver = require("internal.build.driver")
local Lexer = require("lang.lexer")
local Match = require("internal.build.syntax_match")
local Node = require("internal.build.syntax_node")
local RecordCalls = require("internal.build.syntax_record_calls")
local Scopes = require("lang.scopes")

local record LoadTypes
  --- Whether `source` may hold a call to complete: a test of its text.
  mentions: function(source: string): boolean

  --- What the compile splices into `source`, the text `module` of `build` was read from, as
  --- [`ShapeSpecs.splices`](internal.build.syntax_shape_specs) says of its own.
  splices: function(build: Driver.Build, module: string, source: string, recovered?: boolean): RecordCalls.Found
end

local LOAD <const> = "cosmic.load"

function LoadTypes.mentions(source: string): boolean
  return source:find("file_of", 1, true) ~= nil and source:find(LOAD, 1, true) ~= nil
end

--- The names that `text`, a type, begins with: `Parts` of `{string: Parts.View}`. A name before a `:` is that of a
--- parameter or a field, but for the key of a map, which is a name of the language's own or is found by its dot.
local function names_of(text: string): {string}
  local tokens = Lexer.lex(text, "type").tokens
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local count = Lexer.count(tokens)
  for i = 1, count do
    if Lexer.kind(tokens, i) == "identifier" then
      local name = Lexer.text(tokens, i)
      local before = if i > 1 then Lexer.text(tokens, i - 1) else "" end
      local after = if i < count then Lexer.text(tokens, i + 1) else "" end
      local names_a_value = after == ":" and before ~= "{"
      if before ~= "." and not names_a_value and seen[name] == nil then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  return out
end

function LoadTypes.splices(build: Driver.Build, module: string, source: string, recovered?: boolean): RecordCalls.Found
  if not LoadTypes.mentions(source) then return { splices = {} } end
  local read = build:parsed(module)
  if read == nil or RecordCalls.required(read.chunk)[LOAD] == nil then return { splices = {} } end
  build:lower({ module })
  local outcome = build:result(module, false)
  if outcome == nil or (outcome.broken and recovered ~= true) then return { splices = {} } end
  local chunk = outcome.chunk
  local loader = RecordCalls.required(chunk)[LOAD]
  if loader == nil then return { splices = {} } end
  local quoted = "write the type out in the call: `" .. loader .. ".file_of(\"Name\")`"
  local splices: mut {RecordCalls.Splice} = {}
  local pattern = assert(Match.compile("$S.file_of($N, $$$MORE)"))
  for _, hit in ipairs(Match.find_all(pattern, chunk, chunk)) do
    local on = hit.caps["_S"]
    local head: Ast.Node? = if on ~= nil then on.nodes[1] else nil end
    if head == nil or head.kind ~= "Name" or head.text ~= loader then continue end
    --- The refusal of this call for `why`.
    local function refused(why: string, fix: string): RecordCalls.Found
      return RecordCalls.refused(outcome, hit.node, loader .. ".file_of" .. why, fix)
    end
    local named = assert(hit.caps["_N"], "the pattern captures _N")
    local literal = named.nodes[1]
    local written = Lexer.text(chunk.tokens, named.first)
    local plain = written:match("^\"([^\"\\\n]*)\"$") or written:match("^'([^'\\\n]*)'$")
    if literal == nil or literal.kind ~= "String" or plain == nil or not plain:find("%S") then
      if recovered == true then continue end
      return refused(": the type must be a plain quoted string with no escape in it", quoted)
    end
    local here = Scopes.in_scope(outcome.scoped, Node.base(hit.node).first)
    local prelude: mut {string} = {}
    local unnamed: string? = nil
    for _, name in ipairs(names_of(plain)) do
      local binding = here[name]
      if binding ~= nil and binding.top and binding.module ~= "" then
        prelude[#prelude + 1] = "local type " .. name .. " = require(\"" .. binding.module .. "\") "
      elseif binding ~= nil then
        unnamed = unnamed or name
      end
    end
    if unnamed ~= nil then
      if recovered == true then continue end
      return refused(("(%q): %s has no name in another file"):format(plain, unnamed),
        "declare the type in a module, and bind that module at the top level: `local X = require(\"the.module\")`")
    end
    local at = Lexer.stop(chunk.tokens, named.first) - 1
    local text = ", '" .. table.concat(prelude) .. "', function(value: " .. plain .. "): " .. plain .. " return value end"
    local more = hit.caps["___MORE"]
    if more == nil or #more.nodes == 0 then
      splices[#splices + 1] = { at = at, text = text }
    elseif source:sub(at + 1, at + #text) ~= text and recovered ~= true then
      -- A call completed before is left as it is. Any other would give a file the type of another.
      return refused(": the build writes what follows the type", quoted)
    end
  end
  table.sort(splices, function(a: RecordCalls.Splice, b: RecordCalls.Splice): boolean
    return a.at > b.at
  end)
  return { splices = splices }
end

return LoadTypes
