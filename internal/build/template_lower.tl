--- The lowering of a call that takes a template, before a module is checked. A function takes a template where its
--- first parameter is declared [`Template.Source`] and its second is the value the template reads ([`Template.text`],
--- [`Host.reply`]). Each call `M.f("...", data)` of one, where `M` is bound to the `require` of its module and the
--- template is one string literal, becomes `M.f(require("cosmic.template").fill(function(d): string ... end, data))`,
--- the function being what [`Template.inline`] makes of the template. The checker then types `d` from `data`, so a field
--- the value has not got is a type error at the call, as in a `.tmpl`, and nothing reads a template when the program
--- runs. A call of the literal alone, `M.f("...")`, stays as written where the literal has no `{{`, and is refused
--- where it has one, since a slot needs data.
---
--- Which functions take a template is read from the declarations of the modules a module requires ([`Lower.takers`]),
--- so a module that takes a template the same way declares it, and nothing here names it.
---
--- A call on the name of the module that has `fill` itself ([`Template.text`]) reaches it by that name, not a `require`.
---
--- Only three places of a call change: `require("cosmic.template").fill(` goes before the literal, the literal becomes
--- the function, on as many lines as the literal took, and `)` goes after the data. Every other byte stays where it
--- was, so a line of the module is the line it was, and a place after a call on its line moves by what the call grew by
--- ([`SourceParse.original`] gives it back). A template that is refused is a problem at the literal, and the call is
--- left as written: it raises if it runs.
local Ast = require("lang.ast")
local type Failure = require("cosmic.failure")
local Lexer = require("lang.lexer")
local Rewrite = require("lang.rewrite")
local Scopes = require("lang.scopes")

local type SourceParse = require("internal.build.source_parse")

local record Lower
end

--- The module of templates, which declares [`Template.Source`].
local TEMPLATE <const> = "cosmic.template"

--- The modules whose `Source` a function takes a template as, each with the template's mode: a lowered call is given
--- what the module's `fill` makes of it.
local MODES <const>: {string: string} = { [TEMPLATE] = "text", ["cosmic.template.html"] = "html" }

--- The module whose `fill` a lowered call of a template of `mode` is given.
local FILLER <const>: {string: string} = { text = TEMPLATE, html = "cosmic.template.html" }

--- The module `e` requires, where `e` is `require("...")`; nil otherwise.
local function required(e: Ast.Exp): string?
  if not (e.kind == "Call") then return nil end
  local callee, named = e.callee, e.args[1]
  if callee.kind == "Name" and callee.text == "require" and #e.args == 1 and named ~= nil and named.kind == "String" then
    return named.value
  end
  return nil
end

--- The fields of `module`, whose tree is `chunk`, that are functions that take a template, each with its mode: each a
--- top-level `function M.f(p: T.Source, data?: any)` of the name `M` the module returns, where `T` is bound to `require("cosmic.template")` (`text`) or
--- `require("cosmic.template.html")` (`html`), or is the module's own record in one of those. The data is optional and
--- of any type, since a lowered call gives the function the template filled and no data.
function Lower.takers(module: string, chunk: Ast.Chunk): {string: string}
  local out: mut {string: string} = {}
  local templates: mut {string: string} = {}
  -- A function of another record is no field of the module, whatever its name.
  local last = chunk.body.stats[#chunk.body.stats]
  local returned = if last ~= nil and last.kind == "Return" then last.values[1] else nil end
  local own = if returned ~= nil and returned.kind == "Name" then returned.text else "" end
  for _, s in ipairs(chunk.body.stats) do
    if s.kind == "Local" then
      for i, b in ipairs(s.bindings) do
        local v = s.values[i]
        local path = if v ~= nil then required(v) else nil end
        local mode = if path ~= nil then MODES[path] else nil end
        if mode ~= nil then templates[b.name] = mode end
      end
    elseif s.kind == "Function" and #s.path == 2 and s.path[1].text == own and #s.fn.params == 2 then
      local first, second = s.fn.params[1], s.fn.params[2]
      local ty, data = first.type, second.type
      local any = data ~= nil and data.kind == "TypeName" and #data.path == 1 and data.path[1] == "any"
      if second.optional and any and ty ~= nil and ty.kind == "TypeName" and #ty.path == 2 and ty.path[2] == "Source" then
        local t = ty.path[1]
        local mode = templates[t] or (if t == s.path[1].text then MODES[module] else nil end)
        if mode ~= nil then
          out[s.path[2].text] = mode
        end
      end
    end
  end
  return out
end

--- Where the template's `line` and `column` are in the source, for a literal whose token is `at`: line 1 begins after
--- the literal's opening quote or bracket. A column after an escape is near, not exact.
local function source_place(tokens: Lexer.Tokens, at: integer, line: integer, column: integer): (integer, integer)
  local raw = Lexer.text(tokens, at)
  local y, x = Lexer.y(tokens, at), Lexer.x(tokens, at)
  local open = raw:match("^%[=*%[") or raw:sub(1, 1)
  -- A long string drops a newline that directly follows its opening.
  local skips = raw:sub(#open + 1, #open + 1) == "\n" and #open > 1
  if skips then
    return y + line, column
  end
  if line == 1 then
    return y, x + #open + column - 1
  end
  return y + line - 1, column
end

--- Calls `visit` with each node under `root`, `root` first.
local function walk(root: Ast.Node, visit: function(Ast.Node))
  Ast.walk(root, function(node: Ast.Node): boolean
    visit(node)
    return true
  end)
end

--- `text`, whose tree is `chunk`, with each call of a literal to a function that takes a template lowered; nil where
--- the module has none. `takes` says which functions of the modules it requires take one. `name` heads the reasons.
function Lower.lower(text: string, name: string, chunk: Ast.Chunk, takes: SourceParse.Takes): SourceParse.Lowered?
  -- A call of a string literal to a field of a name bound to a `require`, or of a `require` itself, by the names: what
  -- is looked at before the scopes are built, which most modules need not.
  -- A local anywhere in the module that is bound to a `require` may hold a module whose function takes a template.
  local requires: mut {string: mut {string}} = {}
  walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for i, b in ipairs(node.bindings) do
        local v = node.values[i]
        local module = if v ~= nil then required(v) else nil end
        if module ~= nil then
          local held: mut {string} = requires[b.name] or {}
          requires[b.name] = held
          held[#held + 1] = module
        end
      end
    end
  end)
  --- The mode of the template a call's callee object may name a module with `field` that takes, by its text alone;
  --- nil where it names none.
  local function may_take(object: Ast.Exp, field: string): string?
    if object.kind == "Name" then
      for _, module in ipairs(requires[object.text] or {}) do
        local mode = takes(module, field)
        if mode ~= nil then return mode end
      end
    elseif object.kind == "Paren" then
      local module = required(object.inner)
      return if module ~= nil then takes(module, field) else nil end
    end
    return nil
  end
  -- An `html` taker is looked at whatever its first argument is: one given no literal is refused.
  local found = Ast.any(chunk, function(node: Ast.Node): boolean
    if not (node.kind == "Call") then return false end
    local callee, literal = node.callee, node.args[1]
    if not (callee.kind == "Field" and (#node.args == 1 or #node.args == 2) and literal ~= nil) then
      return false
    end
    local mode = may_take(callee.object, callee.name)
    return mode == "html" or (mode ~= nil and literal.kind == "String")
  end)
  if not found then return nil end
  Scopes.build(chunk, name, {})
  -- The bindings that hold a module, and the module each holds.
  local holders: mut {integer: string} = {}
  walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for i, b in ipairs(node.bindings) do
        local v = node.values[i]
        local module = if v ~= nil then required(v) else nil end
        if module ~= nil then holders[b.id] = module end
      end
    end
  end)
  --- A call to lower: its literal, its data, if it has any, and the mode of its template.
  local record Site
    literal: Ast.String
    data?: Ast.Exp
    mode: string
    --- What the call reaches the module of `fill` by: the name it is itself made on, where that is the module, else a
    --- `require` of it.
    filler: string
  end
  --- The calls of an `html` taker given no literal, by their first argument: refused.
  local loose: mut {Ast.Exp} = {}
  local calls: mut {Site} = {}
  -- The literals of the calls that are in no function's body, which run as the module loads.
  -- TODO: a call in a function that the module runs as it loads is not among them, and still overflows the stack at load
  -- where its template has a stage of this module.
  local loading: mut {integer: boolean} = {}
  Ast.walk(chunk, function(node: Ast.Node): boolean
    if node.kind == "FunctionLit" or node.kind == "LocalFunction" or node.kind == "Function" then
      return false
    end
    if node.kind == "Call" and node.args[1] ~= nil then loading[node.args[1].first] = true end
    return true
  end)
  walk(chunk, function(node: Ast.Node)
    if not (node.kind == "Call") then return end
    local callee = node.callee
    if not (callee.kind == "Field") or (#node.args ~= 1 and #node.args ~= 2) then return end
    local object = callee.object
    local module: string? = nil
    if object.kind == "Name" then
      local binding = object.binding
      module = if binding ~= nil then holders[binding] else nil end
    elseif object.kind == "Paren" then
      module = required(object.inner)
    end
    local literal = node.args[1]
    local mode = if module ~= nil then takes(module, callee.name) else nil end
    if mode ~= nil and literal ~= nil and literal.kind == "String" then
      local fills = FILLER[mode] or TEMPLATE
      local filler = if object.kind == "Name" and module == fills then object.text else 'require("' .. fills .. '")' end
      calls[#calls + 1] = { literal = literal, data = node.args[2], mode = mode, filler = filler }
    elseif mode == "html" and literal ~= nil then
      loose[#loose + 1] = literal
    end
  end)
  if #calls == 0 and #loose == 0 then return nil end
  local Template = require("cosmic.template")
  -- A `require` that only the lowered text has is one the build does not follow, so a stage names a module that the
  -- source requires, or the source's own.
  local own = name:gsub("%.tl$", ""):gsub("/init$", ""):gsub("/", ".")
  local modules: mut {string: boolean} = { [own] = true }
  for _, r in ipairs(chunk.requires) do
    modules[r.module] = true
  end
  -- The modules a template that fills as the module loads may name: not its own, which is not loaded yet, so that the
  -- stage's `require` of it would load it again, and again.
  local others: mut {string: boolean} = {}
  for _, r in ipairs(chunk.requires) do
    if r.module ~= own then others[r.module] = true end
  end
  local tokens = chunk.tokens
  local splices: mut {SourceParse.Splice} = {}
  local refused: mut {SourceParse.Refused} = {}
  for _, e in ipairs(loose) do
    local at = e.first
    refused[#refused + 1] = { message = "an html template is a string literal written where the call stands, which " ..
        "the build checks: this one is not", y = Lexer.y(tokens, at), x = Lexer.x(tokens, at),
      offset = Lexer.offset(tokens, at), length = Lexer.length(tokens, at) }
  end
  for _, call in ipairs(calls) do
    local literal = call.literal
    local data = call.data
    local html = call.mode == "html"
    local at = literal.first
    local y = Lexer.y(tokens, at)
    local made, why = Template.inline(literal.value, name .. ":" .. tostring(y), call.mode, modules)
    -- Refused only without the module's own name: the template names a stage of it.
    local early: Failure? = nil
    if made ~= nil and loading[literal.first] == true then
      local _, refusal = Template.inline(literal.value, name .. ":" .. tostring(y), call.mode, others)
      early = refusal
    end
    if data == nil and literal.value:find("{{", 1, true) == nil and not html then
      -- No slot and no data: the text is the template as it is, and the call stays as written.
    elseif data == nil and literal.value:find("{{", 1, true) ~= nil then
      refused[#refused + 1] = { message = "the template has slots and no data: give the value its slots read " ..
          "as the second argument", y = y, x = Lexer.x(tokens, at), offset = Lexer.offset(tokens, at),
        length = Lexer.length(tokens, at) }
    elseif early ~= nil then
      local ty, tx = source_place(tokens, at, early.line or 1, early.column or 1)
      refused[#refused + 1] = { message = "this stage is a function of this module, which is not loaded yet: " ..
          "the template fills as the module loads. Call the function on the value in place of the stage, " ..
          "or fill the template in a function that runs after the module loads", y = ty, x = tx,
        offset = Lexer.offset(tokens, at), length = Lexer.length(tokens, at) }
    elseif made == nil then
      local ty, tx = source_place(tokens, at, why.line or 1, why.column or 1)
      refused[#refused + 1] = { message = why.message, y = ty, x = tx, offset = Lexer.offset(tokens, at),
        length = Lexer.length(tokens, at) }
    else
      -- The function takes as many lines as the literal: one where it is one line, else line N on line N.
      local raw = Lexer.text(tokens, at)
      local _, lines = raw:gsub("\n", "")
      local body = made
      if raw:find("^%[=*%[\n") ~= nil then
        body = "\n" .. made
      end
      local _, made_lines = body:gsub("\n", "")
      if made_lines ~= lines then
        -- The template's lines are not the literal's (a `\n` escape, a `\` before a newline): one line, then the
        -- literal's newlines, so the lines after the call stay where they were.
        body = made:gsub("\n", " ") .. string.rep("\n", lines)
      end
      splices[#splices + 1] = { offset = Lexer.offset(tokens, at), length = Lexer.length(tokens, at),
        text = call.filler .. ".fill(" .. body }
      -- An html template with no slot and no data is lowered too, given nil: unlowered, it raises.
      local last = if data ~= nil then data.last else literal.last end
      local after = Lexer.offset(tokens, last) + Lexer.length(tokens, last)
      splices[#splices + 1] = { offset = after, length = 0, text = if data ~= nil then ")" else ", nil)" end }
    end
  end
  table.sort(splices, function(a: SourceParse.Splice, b: SourceParse.Splice): boolean
    return a.offset < b.offset
  end)
  return { text = Rewrite.splice(text, splices), splices = splices, refused = refused }
end

return Lower
