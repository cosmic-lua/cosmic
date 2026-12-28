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
  if source:find(LOAD, 1, true) ~= nil then return true end
  if source:find("\\[%dxuz]") == nil then return false end
  -- A string may spell it with escapes: `"cosmic\\46load"`.
  local function plain(digits: string, base: integer): string?
    local code = tonumber(digits, base)
    return if code ~= nil and code < 128 then string.char(code) else nil end
  end
  local spelled = source:gsub("\\z%s*", ""):gsub("\\(%d%d?%d?)", function(digits: string): string?
    return plain(digits, 10)
  end)
    :gsub("\\x(%x%x)", function(digits: string): string? return plain(digits, 16) end)
    :gsub("\\u{0*(%x%x?)}", function(digits: string): string? return plain(digits, 16) end)
  return spelled:find(LOAD, 1, true) ~= nil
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
      local next_at = if i + 1 < count and Lexer.text(tokens, i + 1) == "?" then i + 2 else i + 1 end
      local after = if next_at <= count then Lexer.text(tokens, next_at) else "" end
      local names_a_value = after == ":" and before ~= "{"
      if before ~= "." and not names_a_value and seen[name] == nil then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  return out
end

--- Whether the name `node` of the module `outcome` is bound to the module of this call.
local function bound_to_it(outcome: Driver.Outcome, node: Ast.Name): boolean
  -- The bindings are looked at only where the name is one that some binding of the module has.
  local named = false
  for _, statement in ipairs(outcome.chunk.body.stats) do
    if statement.kind == "Local" and assert(statement.bindings[1]).name == node.text then
      named = true
    end
  end
  if not named then return false end
  local binding = Scopes.in_scope(outcome.scoped, node.first)[node.text]
  return binding ~= nil and binding.module == LOAD
end

--- Whether `e` is `require("cosmic.load")` or a probe of it.
local function requires_it(e: Ast.Node): boolean
  if e.kind ~= "Call" then return false end
  local first = e.args[1]
  local probed = first ~= nil and first.kind == "Name" and first.text == "require"
  if not probed and not (e.callee.kind == "Name" and e.callee.text == "require") then
    return false
  end
  for _, given in ipairs(e.args) do
    if given.kind == "String" and given.value == LOAD then return true end
  end
  return false
end

--- Whether `chunk` requires the module of this call for its value.
local function names_it(chunk: Ast.Chunk): boolean
  local found = false
  Node.walk(chunk, function(node: Ast.Node)
    if requires_it(node) then found = true end
  end)
  return found
end

--- The first place in the module `outcome` that takes the module of this call another way than the calls the build
--- completes, or nil: bound to another name, handed on, or read through a `require` in place. A program could give such a
--- call a type and the text of another.
local function stray_use(outcome: Driver.Outcome): Ast.Node?
  local good: mut {integer: boolean} = {}
  for _, statement in ipairs(outcome.chunk.body.stats) do
    if statement.kind == "Local" and #statement.bindings == 1 and #statement.values == 1 then
      local value = assert(statement.values[1])
      if requires_it(value) then good[value.first] = true end
    end
  end
  local stray: Ast.Node? = nil
  Node.walk(outcome.chunk, function(node: Ast.Node)
    if stray ~= nil then return end
    if node.kind == "Call" and node.callee.kind == "Field" and node.callee.name == "file_of" then
      good[node.callee.object.first] = node.callee.object.kind == "Name"
    end
    if (node.kind == "Name" and bound_to_it(outcome, node) and good[node.first] ~= true) or
        (requires_it(node) and good[node.first] ~= true) then
      stray = node
    end
  end)
  return stray
end

function LoadTypes.splices(build: Driver.Build, module: string, source: string, recovered?: boolean): RecordCalls.Found
  if not LoadTypes.mentions(source) then return { splices = {} } end
  local read = build:parsed(module)
  if read == nil or not names_it(read.chunk) then return { splices = {} } end
  build:lower({ module })
  local outcome = build:result(module, false)
  if outcome == nil or (outcome.broken and recovered ~= true) then return { splices = {} } end
  local chunk = outcome.chunk
  if recovered ~= true then
    local stray = stray_use(outcome)
    if stray ~= nil then
      return RecordCalls.refused(outcome, stray, "cosmic.load is taken other than by a call that the build completes",
        "bind it at the top level, as `local Load = require(\"cosmic.load\")`, and call Load.file_of(\"Name\") on that name")
    end
  end
  local loader = RecordCalls.required(chunk)[LOAD]
  if loader == nil then return { splices = {} } end
  local quoted = "write the type out in the call: `" .. loader .. ".file_of(\"Name\")`"
  local splices: mut {RecordCalls.Splice} = {}
  local pattern = assert(Match.compile("$S.file_of($N, $$$MORE)"))
  for _, hit in ipairs(Match.find_all(pattern, chunk, chunk)) do
    local on = hit.caps["_S"]
    local head: Ast.Node? = if on ~= nil then on.nodes[1] else nil end
    if head == nil or head.kind ~= "Name" or not bound_to_it(outcome, head) then continue end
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
