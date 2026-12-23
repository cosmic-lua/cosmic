--- Writes Teal source for a parsed, annotated [`Types.Template`]. Private
--- to [`cosmic.template`].
---
--- Every guarantee a template makes is the type checker's, about what
--- this writes: a template has no run-time engine. A slot's value is bound
--- to a local declared as the union of what the slot's place accepts, so
--- what the checker refuses there is what the place refuses, and then goes
--- through the helper of the place, a local the module declares first:
---
---     text  string | number | html.SafeHtml       escaped, or taken as it is
---     attr  string | number | html.SafeAttr       likewise, for an attribute
---     url   string | html.SafeUrl                 `html.href`, then attribute-escaped
---     url_local string | html.SafeUrl             `html.local_href` (a same-origin reference), likewise
---     urlpart string | number | html.SafeUrlPart  `html.url_part`, after literal text in a URL
---     json  html.SafeJson                         entity-escaped JSON text, the whole value
---     url_trusted html.SafeResourceUrl            `<script src>`, `<link href>`: attribute-escaped, the whole value
---     selector string | number                    `html.escape_css_attr`: an identifier or a string in a CSS selector
---     selector_whole html.SafeSelector            a selector attribute: attribute-escaped, the whole value
---     trigger html.SafeTrigger                    `hx-trigger`: likewise
---     rtext string | number                       `<title>`, `<textarea>`: escaped, no markup
---     ftext string | number                       text in `<svg>`, `<math>`, `<select>`: likewise
---     plain string | number                       a `text` template: as it is
---
--- In an `html` template that function is one of [`cosmic.template.slots`],
--- which tells the members apart as it escapes and returns a plain string.
---
--- A `SafeHtml` is markup checked as plain HTML text, so only a `text`
--- slot takes one: inside `<svg>`, `<math>` or `<select>` the browser
--- reads markup by other rules.
---
--- A number is written with `tostring`: no digit, sign, point, exponent
--- or `inf`/`nan` is a byte HTML treats as markup. A union of one userdata
--- type and others is one Teal can tell apart (`v is string`); a union of
--- two userdata types is not, which is why a slot is never given
--- `SafeHtml | SafeAttr`.
---
--- A stage returns one value. Each stage's call is the argument of `_one`,
--- an identity of one parameter, so the checker refuses a stage declared to
--- return a fixed number of values above one, whether a slot, a condition
--- or another stage takes it. Teal reads a variadic result (`T...`) as one
--- argument, so a stage declared so passes the checker, and what holds it
--- to one value is `_one` dropping the rest at run time.
---
--- The record's module is required with `local type`, which loads nothing
--- at run time, unless a stage reads it too: so a declaration (`.d.tl`)
--- can export the record, and a module's body does not run for its types.
--- The module must return the record type itself, as a `.d.tl` or `local
--- record M ... end return M` does: one that returns a value of it is
--- refused at the `{{type}}`'s line, since `require` then returns no
--- type.
---
--- Line N of the template is line N of the module. The requires, the
--- helpers, `render`'s header and `local parts`, where there is a list, share the `{{type}}`'s
--- line, after a blank line for each blank line before it, so an error
--- in them (a refused require, an unknown record type) names that line;
--- each action is written on its line, with the
--- newlines of literal text, of a multi-line action and of trimmed
--- whitespace kept as blank ones; literal text and slots with no block
--- between them are joined to one piece where the last of them starts; the `return` is on the
--- template's last line. A template with `{{define}}`s is the record
--- `_Module`, declared in the head with `render` as its first function:
--- `render`'s `return` shares the first define's line, each define is
--- `function _Module.name` on its own lines with a `return` on its
--- `{{end}}`'s, and a stage `| name` calls `_Module.name`, which any
--- function of the record may, itself too, where a local function may
--- call only those made before it. A call reads the field when it runs;
--- the fields are not `mut`, so checked code cannot replace one. So a checker or run-time error names the
--- template's line. A column is the module's, not the template's: the
--- line is what the build maps back, and a column map is not worth its
--- cost until something reads columns.
---
--- The names the module declares are `render`, `parts`, `d` (the value
--- `render` or a define is given, which `$` names) and `d1`, `d2` and so on (dot in each
--- `range` and `with`, which a range's element variable names too, a
--- range's index variable, and the list of a `range` that has an `else`),
--- so a template's variable is never declared under its own name and can
--- shadow nothing; `v` (a slot's value, in a block of its own, and
--- `_one`'s parameter), `s1`, `s2` and so on (the text of each slot
--- that is joined to others or to literal text, or is all a function
--- makes), `T` (`_one`'s type parameter), and the helpers
--- `_one`, `_text`, `_rtext`, `_ftext`, `_attr`, `_url`, `_lurl`, `_part`, `_json`,
--- `_sel`, `_wsel`, `_trig` and `_turl`; a module that
--- is required is named by the last word of its path, or that word, `_`
--- and a number when the name is taken, reserved, or a keyword, so a name
--- is never declared twice. A name a
--- loop or `with` does not read is written `_`, which is not a warning.
--- A range's index is `ipairs`'s, an integer from 1.

local types = require("cosmic.template.types")

--- The names generated code uses or that read as syntax, which a required
--- module is never named.
local RESERVED <const>: mut {string: boolean} = {}
for _, word in ipairs({
    "parts", "render", "d", "v", "T", "_", "_Module", "_module", "_one", "_sure", "_text", "_rtext", "_ftext", "_attr", "_url", "_lurl", "_part",
    "_json", "_sel", "_wsel", "_trig", "_turl", "record", "enum", "type", "global",
    "interface", "is", "as", "where", "self", "macroexp",
    -- The standard library and its globals, which a required module must
    -- not shadow (a module named `string` would break every `string.format`
    -- the template's own stages call), and the types Teal reads by name.
    "_G", "_ENV", "_VERSION", "arg", "assert", "bit32", "collectgarbage", "coroutine", "debug", "dofile",
    "error", "getmetatable", "io", "ipairs", "load", "loadfile", "loadstring", "math", "module", "must", "next", "os",
    "package", "pairs", "pcall", "print", "rawequal", "rawget", "rawlen", "rawset", "require", "select",
    "setmetatable", "string", "table", "tonumber", "tostring", "unpack", "utf8", "warn", "xpcall",
    "any", "boolean", "function", "integer", "number", "thread", "userdata",
}) do
  RESERVED[word] = true
end

--- The helpers, in the order they are declared.
local HELPER_ORDER <const>: {types.Slot} = { "plain", "text", "rtext", "ftext", "attr", "url", "url_local", "urlpart",
  "json", "selector", "selector_whole", "trigger", "url_trusted" }

--- The name of each place's helper; `_text` where none is given.
local HELPER <const>: {types.Slot: string} = {
  rtext = "_rtext", ftext = "_ftext", attr = "_attr", url = "_url", url_local = "_lurl", urlpart = "_part",
  json = "_json", selector = "_sel", selector_whole = "_wsel", trigger = "_trig", url_trusted = "_turl",
}

--- The function of [`cosmic.template.slots`] each helper is; `plain`, the slot of a `text` template, has none.
local ESCAPER <const>: {types.Slot: string} = {
  text = "text", rtext = "plain", ftext = "plain", attr = "attr", url = "url", url_local = "local_url",
  urlpart = "url_part", json = "json", selector = "css", selector_whole = "selector", trigger = "trigger",
  url_trusted = "resource_url",
}

--- What each place takes that is escaped for it.
local TAKES <const>: {types.Slot: string} = {
  plain = "string | number", text = "string | number", rtext = "string | number", ftext = "string | number",
  attr = "string | number", url = "string", url_local = "string", urlpart = "string | number",
  selector = "string | number",
}

--- The type of [`cosmic.html`] each place takes as it is.
local SAFE <const>: {types.Slot: string} = {
  text = "SafeHtml", attr = "SafeAttr", url = "SafeUrl", url_local = "SafeUrl", urlpart = "SafeUrlPart",
  json = "SafeJson", selector_whole = "SafeSelector", trigger = "SafeTrigger", url_trusted = "SafeResourceUrl",
}

local function helper_name(ctx: types.Slot): string
  return HELPER[ctx] or "_text"
end

--- A name the template takes, and whether the loop or `with` that made
--- it has read it.
local record Dot
  name: string
  mut used: boolean
end

--- The modules the generated source requires, in the order first needed,
--- each with the name it is given, and those whose value it reads. The
--- rest it requires as `local type`, which loads nothing at run time.
local record Imports
  order: mut {string}
  alias_of: mut {string: string}
  taken: mut {string: boolean}
  as_value: mut {string: boolean}
end

--- What generation carries: the text so far, the generated line it is
--- on, the modules and helpers needed, whether a stage needs `_one`, and
--- the name counter.
local record Gen
  pieces: mut {string}
  --- The pieces a header finished after its body replaces, by place in `pieces`.
  patched: mut {integer: string}
  mut line: integer
  mut started: boolean
  mode: types.Mode
  imports: Imports
  mut html: string
  helpers: mut {types.Slot: boolean}
  mut staged: boolean
  --- Whether an arm reads the value its condition tested, through `_sure`.
  mut tested: boolean
  mut dots: integer
  --- How many slots have a local of their own (`s1`).
  mut slots: integer
  --- Whether the function being written adds a piece to its list.
  mut listed: boolean
  --- What `$` names.
  mut root: Dot
  --- The template's variables in scope, by name without the `$`.
  vars: mut {string: Dot}
  --- The local an `{{if}}` has bound a field path to, by the path as
  --- written in the source (`d.error`), while the arm it guards is written.
  bound: mut {string: Dot}
  --- The local each `{{define}}` is, by its name.
  defines: mut {string: string}
end

--- The declaration of the output's pieces, which a function whose output
--- is more than one starts with.
local PIECES <const> = "local parts: mut {string} = {}"

--- The start of a statement that adds to the output.
local APPEND <const> = "parts[#parts + 1] = "

--- The most slots one piece joins: each holds a local while the piece is
--- made, and a register as it is joined, of which a function has 200 and 255.
local JOINED <const> = 16

--- Quotes `text` as a Teal string literal.
local function quote(text: string): string
  local escapes: {string: string} = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r",
    ["\t"] = "\\t" }
  return '"' .. text:gsub('[%c\\"]', function(c: string): string
    return escapes[c] or string.format("\\%03d", (assert(c:byte(), "the pattern matches one byte")))
  end) .. '"'
end

--- The name `module_path` is required as; required as a type unless
--- [`value_alias`] also asks for it.
local function alias_for(g: Gen, module_path: string): string
  local imports = g.imports
  local existing = imports.alias_of[module_path]
  if existing ~= nil then
    return existing
  end
  local base = module_path:match("[^.]+$") or module_path
  local alias = base
  local number = 1
  while RESERVED[alias] == true or types.keywords[alias] == true or imports.taken[alias] == true or alias:find("^d%d*$") ~= nil or
      alias:find("^s%d+$") ~= nil do
    number = number + 1
    alias = base .. "_" .. tostring(number)
  end
  imports.order[#imports.order + 1] = module_path
  imports.alias_of[module_path] = alias
  imports.taken[alias] = true
  return alias
end

--- The name `module_path` is required as, for its value.
local function value_alias(g: Gen, module_path: string): string
  g.imports.as_value[module_path] = true
  return alias_for(g, module_path)
end

--- `base` then the field `name`: `.name`, or `["name"]` for a keyword.
local function member(base: string, name: string): string
  if types.keywords[name] == true then
    return base .. '["' .. name .. '"]'
  end
  return base .. "." .. name
end

--- The expression for `pipe` at `dot`: its path of fields from its head,
--- each stage wrapped round what is before it and held to one value by
--- `_one`. A path an enclosing `{{if}}` tested is read from the local that
--- test bound, unless `raw` asks for the path itself: only a local is
--- narrowed, so the checker takes the guarded reads as the test's value.
local function value(g: Gen, pipe: types.Pipeline, dot: Dot, raw?: boolean): string
  local head = dot
  if pipe.head == "root" then
    head = g.root
  elseif pipe.head == "variable" then
    local variable = g.vars[pipe.name]
    if variable == nil then
      error("cosmic.template: codegen met $" .. pipe.name .. ", which the parser let through unbound")
    end
    head = variable
  end
  head.used = true
  -- The path as the source writes it, which `g.bound` is keyed by, beside
  -- the expression, in which a prefix an enclosing test bound is its local.
  local written = head.name
  local expr = head.name
  for _, field in ipairs(pipe.path) do
    written = member(written, field)
    expr = member(expr, field)
    local held = if raw ~= true then g.bound[written] else nil end
    if held ~= nil then
      held.used = true
      expr = held.name
    end
  end
  if raw == true then
    expr = written
  end
  for _, stage in ipairs(pipe.stages) do
    g.staged = true
    local func = if stage.module_path == "" then g.defines[stage.func] else
      member(value_alias(g, stage.module_path), stage.func) end
    if func == nil then
      error("cosmic.template: codegen met | " .. stage.func .. ", which the parser let through undefined")
    end
    local call: mut {string} = { expr }
    for _, given in ipairs(stage.args) do
      if given.kind == "string" then
        call[#call + 1] = quote(given.text)
      elseif given.kind == "number" then
        call[#call + 1] = given.text
      else
        call[#call + 1] = value(g, assert(given.path, "the parser gives a path argument its path"), dot)
      end
    end
    expr = "_one(" .. func .. "(" .. table.concat(call, ", ") .. "))"
  end
  return expr
end

--- Moves to template line `line`, writing the newlines between.
local function to_line(g: Gen, line: integer)
  while g.line < line do
    g.pieces[#g.pieces + 1] = "\n"
    g.line = g.line + 1
    g.started = false
  end
end

--- Writes `code` as the next statement of the line, and returns where in
--- the pieces it went, for a header that is finished after its body.
local function put(g: Gen, code: string): integer
  g.pieces[#g.pieces + 1] = (if g.started then " " else "" end) .. code
  g.started = true
  return #g.pieces
end

--- The first arm of a range or with `node`, which the parser gives every
--- block.
local function first_branch(node: types.Node): types.Branch
  local arm = node.branches[1]
  if arm == nil then
    error("cosmic.template: codegen met a {{" .. node.kind .. "}} with no arm, which the parser let through")
  end
  return arm
end

--- Writes the node list `body`, whose dot is `dot`.
local emit: function(g: Gen, body: {types.Node}, dot: Dot)

--- The type a slot at `ctx` accepts, as source.
local function accepts(g: Gen, ctx: types.Slot): string
  local plain, safe = TAKES[ctx], SAFE[ctx]
  if safe == nil then
    return (assert(plain, "a slot that takes no safe value takes text"))
  end
  return (if plain ~= nil then plain .. " | " else "" end) .. g.html .. "." .. safe
end

--- The name of [`cosmic.template.slots`], which a module requires once a slot or a condition asks for it.
local function slots_alias(g: Gen): string
  return value_alias(g, "cosmic.template.slots")
end

--- The statement that gives `target` the text of `expr` at a slot. The value
--- is first bound to a local of the type the slot accepts: a mismatch is
--- then reported at the slot, in a message that spells the type, where an
--- argument of the helper alone would be reported, the first time its type
--- is met, where the field was declared, in another file.
local function slot_statement(g: Gen, ctx: types.Slot, expr: string, target: string): string
  g.helpers[ctx] = true
  if ESCAPER[ctx] ~= nil then
    slots_alias(g)
  end
  return "do local v: " .. accepts(g, ctx) .. " = " .. expr .. " " .. target .. helper_name(ctx) .. "(v) end"
end

--- A fresh name for dot.
local function new_dot(g: Gen): Dot
  g.dots = g.dots + 1
  return { name = "d" .. tostring(g.dots), used = false }
end

--- The condition that `expr` holds in a template: it is not nil, not false and not empty (`""`, or a table with no
--- key), as [`html.filled`] says.
local function filled(g: Gen, expr: string): string
  local holder = if g.mode == "html" then slots_alias(g) else value_alias(g, "cosmic.html") end
  return holder .. ".filled(" .. expr .. ")"
end

--- Writes an `if` or a `with`, or a `range`.
local function block(g: Gen, node: types.Node, dot: Dot) -- checked: not_assigned
  to_line(g, node.line)
  if node.kind == "range" then
    -- While its body runs, a range holds five of the function's locals (the
    -- loop's three hidden ones, the index or `_`, and dot), six with an
    -- `else`, and Lua allows a function 200: a module whose ranges nest
    -- about 36 deep (30 with an `else`) does not load, Lua naming the
    -- template's line ("too many local variables"). That stays: no template
    -- nests so deep, and a function per body, which would lift the limit,
    -- costs a closure each time a range runs. A `with`, and an `if` arm
    -- that reads the path it tests, hold two (the value and its `_sure`).
    local arm = first_branch(node)
    local other = node.branches[2]
    local inner = new_dot(g)
    local index: Dot = { name = "_", used = false }
    if arm.index ~= "" then
      index = new_dot(g)
    end
    -- The list is read where the range stands, before its variables are.
    local source = value(g, assert(arm.pipeline), dot)
    if arm.index ~= "" then
      g.vars[arm.index] = index
    end
    if arm.element ~= "" then
      g.vars[arm.element] = inner
    end
    local opening = ""
    if other ~= nil then
      -- The list is read once, then tested for a first element: ipairs
      -- makes no step exactly when there is none.
      local list = new_dot(g).name
      opening = "do local " .. list .. " = " .. source .. " if " .. list .. "[1] ~= nil then "
      source = list
    end
    local head = put(g, "")
    emit(g, arm.body, inner)
    g.vars[arm.index] = nil
    g.vars[arm.element] = nil
    local held = assert(g.pieces[head], "put made the piece at this place")
    g.patched[head] = held .. opening .. "for " .. (if index.used then index.name else "_" end) .. ", " ..
      (if inner.used then inner.name else "_" end) .. " in ipairs(" .. source .. ") do"
    if other ~= nil then
      to_line(g, other.line)
      put(g, "end else")
      emit(g, other.body, dot)
      to_line(g, node.close_line)
      put(g, "end end")
    else
      to_line(g, node.close_line)
      put(g, "end")
    end
  elseif node.kind == "with" then
    local arm = first_branch(node)
    -- The value is read once, tested, and then read in the arm as a local of the type it has where it holds: what
    -- `filled` holds of is never nil.
    local held = new_dot(g).name
    local inner = new_dot(g)
    put(g, "do local " .. held .. " = " .. value(g, assert(arm.pipeline), dot) .. " if " .. filled(g, held) .. " then")
    local sure = put(g, "")
    emit(g, arm.body, inner)
    if inner.used then
      g.tested = true
      g.patched[sure] = assert(g.pieces[sure], "put made the piece") .. "local " .. inner.name .. " = _sure(" .. held .. ")"
    end
    local other = node.branches[2]
    if other ~= nil then
      to_line(g, other.line)
      put(g, "else")
      emit(g, other.body, dot)
    end
    to_line(g, node.close_line)
    put(g, "end end")
  else
    -- A field path an arm tests is bound to a local before it is tested:
    -- the test narrows the local, and the arm reads it.
    local function bindable(pipeline: types.Pipeline?): string?
      if pipeline == nil or #pipeline.stages > 0 or #pipeline.path == 0 then
        return nil
      end
      local written = value(g, pipeline, dot, true)
      return if g.bound[written] == nil then written else nil end
    end
    local any = false
    for _, arm in ipairs(node.branches) do
      any = any or bindable(arm.pipeline) ~= nil
    end
    -- A chain with a bound arm is flat, one `do` block to an arm in a
    -- `repeat` that each arm leaves by `break`, so that its depth does not
    -- grow with the arms (the checker nests by block) and a path is read
    -- only when the arms before it have failed.
    local flat = any and #node.branches > 1
    local closing = ""
    for at, arm in ipairs(node.branches) do
      to_line(g, arm.line)
      local pipeline = arm.pipeline
      local written = if pipeline ~= nil then bindable(pipeline) else nil end
      local bound: Dot? = nil
      local sure = 0
      local sure_of = ""
      local lead = if at == 1 and flat then "repeat " else "" end
      if pipeline == nil then
        put(g, if flat then closing else "else" end)
        closing = if flat then "" else "end" end
      else
        local tested = value(g, pipeline, dot)
        if written ~= nil then
          local held = new_dot(g).name
          bound = new_dot(g)
          put(g, closing .. (if closing ~= "" then " " else "" end) .. lead .. "do local " .. held .. " = " .. tested ..
              " if " .. filled(g, held) .. " then")
          sure = put(g, "")
          sure_of = held
          g.bound[written] = bound
          closing = if flat then "break end end" else "end end" end
        elseif flat then
          put(g, closing .. (if closing ~= "" then " " else "" end) .. lead .. "if " .. filled(g, tested) .. " then")
          closing = "break end"
        else
          put(g, (if at == 1 then "if " else "elseif " end) .. filled(g, tested) .. " then")
          closing = "end"
        end
      end
      emit(g, arm.body, dot)
      if written ~= nil then
        g.bound[written] = nil
        local b = assert(bound, "a bound arm made its local")
        if b.used then
          g.tested = true
          g.patched[sure] = assert(g.pieces[sure], "put made the piece") .. "local " .. b.name .. " = _sure(" ..
            sure_of .. ")"
        end
      end
    end
    to_line(g, node.close_line)
    if flat then
      put(g, closing .. (if closing ~= "" then " " else "" end) .. "until true")
    else
      put(g, closing)
    end
  end
end

--- How many nodes of `body` from `from` on make one piece, literal text and at most [`JOINED`] slots, and how many of
--- them are slots.
local function run_length(body: {types.Node}, from: integer): integer, integer
  local slots, length = 0, 0
  for at = from, #body do
    local node = body[at]
    if node == nil or node.kind ~= "text" and node.kind ~= "interp" then break end
    if node.kind == "interp" then
      if slots == JOINED then break end
      slots = slots + 1
    end
    length = length + 1
  end
  return length, slots
end

--- Writes what makes the texts of the slots among the `length` nodes of `body` from `from` on, each a local on its
--- slot's line, and returns the expression that joins them to the literal text, for the line the last node starts on.
local function joined(g: Gen, body: {types.Node}, dot: Dot, from: integer, length: integer): string
  local operands: mut {string} = {}
  local literal = ""
  for at = from, from + length - 1 do
    local node = assert(body[at], "a run is of nodes")
    if node.kind == "text" then
      literal = literal .. node.text
    else
      if literal ~= "" then
        operands[#operands + 1] = quote(literal)
        literal = ""
      end
      g.slots = g.slots + 1
      local name = "s" .. tostring(g.slots)
      to_line(g, node.line)
      put(g, "local " .. name .. ": string " ..
          slot_statement(g, node.ctx, value(g, assert(node.pipeline), dot), name .. " = "))
      operands[#operands + 1] = name
    end
  end
  if literal ~= "" or #operands == 0 then
    operands[#operands + 1] = quote(literal)
  end
  return table.concat(operands, " .. ")
end

emit = function(g: Gen, body: {types.Node}, dot: Dot)
  local at = 1
  while at <= #body do
    local node = assert(body[at], "the walk ends at the last node")
    local length, slots = run_length(body, at)
    if length == 0 then
      block(g, node, dot)
      at = at + 1
    else
      g.listed = true
      to_line(g, node.line)
      if length == 1 and node.kind == "interp" then
        put(g, slot_statement(g, node.ctx, value(g, assert(node.pipeline), dot), APPEND))
      else
        -- The slots' locals end with the piece.
        local scoped = slots > 0
        if scoped then put(g, "do") end
        local text = joined(g, body, dot, at, length)
        to_line(g, assert(body[at + length - 1], "a run is of nodes").line)
        put(g, APPEND .. text .. (if scoped then " end" else "" end))
      end
      at = at + length
    end
  end
end

--- Writes `body` as all a function makes, and returns what starts the function, which is [`PIECES`] or nothing, and the
--- expression of its text: a body that is one piece is joined where it is returned, with no list, and one of blocks that
--- hold neither text nor a slot makes none.
local function whole(g: Gen, body: {types.Node}, dot: Dot): string, string
  local length, _ = run_length(body, 1)
  if length == #body then
    local text = joined(g, body, dot, 1, #body)
    return "", text
  end
  g.listed = false
  emit(g, body, dot)
  if not g.listed then return "", quote("") end
  return " " .. PIECES, "table.concat(parts)"
end

--- The helper of the slots at `ctx`, as source: in an `html` template the function of [`cosmic.template.slots`] that
--- escapes for the place, which the code calls by a local.
local function helper(g: Gen, ctx: types.Slot): string
  local escaper = ESCAPER[ctx]
  if escaper == nil then
    return "local function _text(v: string | number): string if v is number then return tostring(v) end return v end"
  end
  return "local " .. helper_name(ctx) .. " = " .. slots_alias(g) .. "." .. escaper
end

--- Adds to `head` what a stage (`_one`) and a tested value (`_sure`) go through, where the template has one: in an
--- `html` template the functions of [`cosmic.template.slots`], and in a `text` one, which does not require it, its own.
local function value_helpers(g: Gen, head: mut {string})
  if g.staged then
    local one = if g.mode == "html" then "local _one = " .. slots_alias(g) .. ".one" else
      "local function _one<T>(v: T): T return v end" end
    head[#head + 1] = one
  end
  if g.tested then
    local sure = if g.mode == "html" then "local _sure = " .. slots_alias(g) .. ".sure" else
      "local function _sure<T>(v: T?): T return (must(v)) end" end
    head[#head + 1] = sure
  end
end

--- The names of the generated code that are not fields, apart from the required modules' aliases: what an inline
--- template's function renames, so that none shadows a local where its call stands.
local OWN <const>: {string: boolean} = {
  parts = true, d = true, v = true, p = true, _one = true, _sure = true, _text = true, _rtext = true, _ftext = true,
  _attr = true, _url = true, _lurl = true, _part = true, _json = true, _sel = true, _wsel = true,
  _trig = true, _turl = true,
}

--- `src`, generated source, with each name in `names` (and `d` or `s` followed by digits) given the prefix `__tpl_`, where it
--- stands as a name: not in a string literal (generated code writes only double-quoted ones) and not after a `.`
--- (a field).
local function hygienic(src: string, names: {string: boolean}): string
  local out: mut {string} = {}
  local i, n = 1, #src
  while i <= n do
    local c = src:sub(i, i)
    if c == '"' then
      local j = i + 1
      while j <= n do
        local q = src:sub(j, j)
        if q == "\\" then
          j = j + 2
        elseif q == '"' then
          break
        else
          j = j + 1
        end
      end
      out[#out + 1] = src:sub(i, j)
      i = j + 1
    elseif c:match("[%a_]") ~= nil then
      local word = src:match("^[%w_]+", i) or c
      local before = if i > 1 then src:sub(i - 1, i - 1) else "" end
      local own = names[word] == true or word:match("^[ds]%d+$") ~= nil
      out[#out + 1] = if own and before ~= "." then "__tpl_" .. word else word end
      i = i + #word
    else
      local j = src:find('[%a_"]', i) or (n + 1)
      out[#out + 1] = src:sub(i, j - 1)
      i = j
    end
  end
  return table.concat(out)
end

local record Codegen
end

--- Teal source for `template`.
--- @param template types.Template The tree, its slots' places set
--- The source is in the new checker's grammar, which holds a project to what no
--- ceiling excuses: `parts` is a `mut {string}`, and the module returns a local declared with its record type, not a table
--- literal that no declaration describes.
--- @return string Source that has as many lines as the template
function Codegen.generate(template: types.Template): string
  local g: Gen = { pieces = {}, patched = {}, line = template.line, started = false, mode = template.mode,
    imports = { order = {}, alias_of = {}, taken = {}, as_value = {} }, html = "", helpers = {}, staged = false,
    tested = false, dots = 0, slots = 0, listed = false, root = { name = "d", used = false }, vars = {}, bound = {}, defines = {} }
  -- A template with defines is a record of functions, declared first,
  -- which each function may call, itself too: a local function may call
  -- only those made before it.
  for _, define in ipairs(template.defines) do
    g.defines[define.name] = "_Module." .. define.name
  end
  local type_alias = alias_for(g, template.import_path)
  if template.mode == "html" then
    g.html = value_alias(g, "cosmic.html")
  end
  local result = if template.mode == "html" then g.html .. ".SafeHtml" else "string" end
  local function finish(output: string): string
    return "return " .. (if template.mode == "html" then g.html .. ".trust(" .. output .. ")" else output end) .. " end"
  end
  local pieces, text = whole(g, template.body, g.root)
  local main_used = g.root.used
  -- Each define is a function of its own, on its lines, after render's
  -- `return`, which shares the first define's line.
  for at, define in ipairs(template.defines) do
    to_line(g, define.line)
    if at == 1 then
      put(g, finish(text))
    end
    local root: Dot = { name = "d", used = false }
    g.root = root
    local header = put(g, "")
    local own_pieces, own_text = whole(g, define.body, root)
    g.patched[header] = assert(g.pieces[header], "put made the piece at this place") ..
      "function _Module." .. define.name .. "(" .. (if root.used then "d" else "_" end) .. ": " .. type_alias .. "." ..
      define.type_name .. "): " .. result .. own_pieces
    to_line(g, define.end_line)
    put(g, finish(own_text))
  end

  local head: mut {string} = {}
  if g.mode == "html" and (g.staged or g.tested) then
    slots_alias(g)
  end
  for _, path in ipairs(g.imports.order) do
    local alias = assert(g.imports.alias_of[path], "alias_for names every path it orders")
    head[#head + 1] = (if g.imports.as_value[path] == true then "local " else "local type " end) .. alias ..
      " = require(\"" .. path .. "\")"
  end
  value_helpers(g, head)
  for _, ctx in ipairs(HELPER_ORDER) do
    if g.helpers[ctx] == true then
      local made = helper(g, ctx)
      head[#head + 1] = made
    end
  end
  local signature = "(" .. (if main_used then "d" else "_" end) .. ": " .. type_alias .. "." .. template.type_name ..
    "): " .. result
  local ending = ""
  if #template.defines == 0 then
    head[#head + 1] = "local function render" .. signature .. pieces
    -- The module's value is a local of a record type that declares `render`, which is what a requirer reads its type from.
    ending = finish(text) .. " local record _Module render: function(d: " .. type_alias .. "." .. template.type_name ..
      "): " .. result .. " end local _module: _Module = {render = render} return _module"
  else
    head[#head + 1] = "local record _Module end function _Module.render" .. signature .. pieces
    ending = "return _Module"
  end

  to_line(g, template.lines)
  put(g, ending)
  local body: mut {string} = {}
  for i, piece in ipairs(g.pieces) do
    body[#body + 1] = g.patched[i] or piece
  end
  return string.rep("\n", template.line - 1) .. table.concat(head, " ") .. " " ..
    table.concat(body) .. "\n"
end

--- Teal source for `template`, a template given to [`Template.text`] or [`cosmic.template.html`] ([`Parse.inline`]): a
--- function literal of one parameter, dot, which the checker takes the type of from where it stands, returning the
--- text. Its requires and helpers are locals of its body, and line N of the template is line N of the source, as in
--- [`Codegen.generate`]. An `html` template's text is its markup, each slot escaped for its place; the function
--- returns it as a string, which [`cosmic.template.html`]'s `fill` makes the `SafeHtml` (the return type cannot name
--- a local of the body).
--- @param template types.Template The tree of a template with no header and no `{{define}}`, its slots' places set
--- @return string A function literal, `function(d): string ... end`
function Codegen.inline(template: types.Template): string
  local g: Gen = { pieces = {}, patched = {}, line = 1, started = false, mode = template.mode,
    imports = { order = {}, alias_of = {}, taken = {}, as_value = {} }, html = "", helpers = {}, staged = false,
    tested = false, dots = 0, slots = 0, listed = false, root = { name = "d", used = false }, vars = {}, bound = {}, defines = {} }
  if template.mode == "html" then
    -- Slots name its types alone: `fill` makes the text the SafeHtml.
    g.html = alias_for(g, "cosmic.html")
  end
  local pieces, text = whole(g, template.body, g.root)
  to_line(g, template.lines)
  put(g, "return " .. text .. " end")
  local body: mut {string} = {}
  for i, piece in ipairs(g.pieces) do
    body[#body + 1] = g.patched[i] or piece
  end
  local written = table.concat(body)
  local head: mut {string} = { "function(" .. (if g.root.used then "d" else "_" end) .. "): string" .. pieces }
  -- A stage reads its module's value; only a slot that takes a safe value names a type of cosmic.html's.
  local typed = false
  for ctx in pairs(g.helpers) do
    typed = typed or SAFE[ctx] ~= nil
  end
  if g.mode == "html" and (g.staged or g.tested) then
    slots_alias(g)
  end
  for _, path in ipairs(g.imports.order) do
    local alias = assert(g.imports.alias_of[path], "alias_for names every path it orders")
    local by_value = g.imports.as_value[path] == true
    if by_value or typed then
      head[#head + 1] = (if by_value then "local " else "local type " end) .. alias .. " = require(\"" .. path .. "\")"
    end
  end
  value_helpers(g, head)
  for _, ctx in ipairs(HELPER_ORDER) do
    if g.helpers[ctx] == true then
      local made = helper(g, ctx)
      head[#head + 1] = made
    end
  end
  local names: mut {string: boolean} = {}
  for name in pairs(OWN) do
    names[name] = true
  end
  for _, alias in pairs(g.imports.alias_of) do
    names[alias] = true
  end
  return hygienic(table.concat(head, " ") .. " " .. written, names)
end

return Codegen
