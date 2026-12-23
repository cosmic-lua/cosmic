--- The error-slot discipline of doc/design.md's third principle (the eleven rules below), checked against the new
--- checker's syntax tree and the type it gave each node ([`internal.build.syntax_report`]). The rules, the exemptions
--- ([`internal.build.contract_rules`]'s `own_exemptions`, keyed by `"file:function"`) and the words of a problem are those of the
--- fork's contracts, which this replaced, so a module it held is held here and a breach is told alike. What reads the
--- tree and the types differently is below.
---
--- **The callee.** A call's function is the one the checker took ([`lang.check`]'s `callees`, by the id of the call node):
--- a method call has no node for its callee, and the fork kept the type at the callee's position. A call of an
--- overloaded function is judged by the overload taken, where the fork saw a `poly` and judged none.
---
--- **A function's results** are those of its return list, which the lowering typed ([`lang.declarations`]'s `types`, by the
--- id of each type node), and a function that returns one of several lists of values ([`Ast.Rets`]) is none of the fork's
--- fallible functions. A trailing `T...` is the last result with the list marked variadic.
---
--- **A failure as a value.** A function that returns its value alone or a [`cosmic.failure`] record (`(T) | (nil,
--- Failure)`, or `(true) | (false, Failure)` for an effect) is the failure convention of the new grammar. The failure is
--- read alike beside lists of any other shape (`(T, U) | (nil, Failure)`, `(true) | (false) | (nil, Failure)`) and with
--- values after its record (`(T) | (nil, Failure, boolean)`). A call of one that stands alone ignores the failure, and
--- rule 1 refuses it. A value read alone from `(T) | (nil, Failure)` is `T?`, whose nil is the failure: the checker holds
--- it to a test, so its record may be left unread. The lone `boolean` of an effect is a dropped slot, as a `boolean,
--- string` function's is. A function that returns a `Failure?` alone (an effect with no value) is dropped by a
--- statement in the same way, and rule 1 refuses that call too.
---
--- Two places lose the failure of a lone `T?` with no one told, and rule 1 refuses the call there. An `any` parameter takes
--- the nil untested. An `or` whose value is used goes on with its right, whatever the failure on its left was (`f() or ""`,
--- and `f() or g()` alike). The value is followed past parentheses, the arms of an `if` expression, and the right of an
--- `and` or an `or`; the left of an `and` tests it. A value put in a field or a name first is not followed.
---
--- Rule 5 holds a function whose signature is its own: one whose every return gives a value never fails. Where a slot
--- declares the signature, the slot declares the failure, so what fills it may never fail ([`fills_slot`]). A named function
--- stored into a slot is let off by an exemption. Rules 2 to 4 need no reading of these functions, since the checker holds
--- each return to one of the lists. A function that returns one of several lists and none that is a failure's (`(true, R) |
--- (false, E)`) no rule reads.
---
--- **A name** is the binding the scope builder resolved it to ([`Scopes.Scoped.resolved`]), where the fork followed its
--- text by position: a reason a statement stores is followed by the binding or the field it stores into (rule 6 below says
--- what it does not follow), and the raw module a chunk is handed by the binding that holds it (rule 7).
---
--- **Bindings of C.** [`cosmic.sys`] and the raw process and socket tables are typed from the declarations the build derives
--- from their headers ([`internal.build.gen_syscalls`], whose `targets` are the tables the contract holds), so their
--- calls are judged by rules 1 and 6, rule 11 reads them, and a function stored into a field of one is a stand-in for a
--- binding (rule 5's exception), by the type of the field's owner. A program checked without them (`external` in
--- [`lang.declarations`]) has their calls untyped, and so unjudged.
---
--- **Declaring a binding.** A declaration file (`.d.tl`) opts in with the line `--- @kind binding` on a line of its own
--- (LF or CR LF), as the generator writes it into what it derives. Its kind is then `binding` in the build's `inputs`
--- ([`internal.build.analysis_schema`]), and every call of its module's functions is held as a call of [`cosmic.sys`] is: the failure
--- is handled (rule 1), a reason is not parsed (rule 6), an exported function does not return a bare boolean over one (rule
--- 11), and a function stored into a field of its table is a stand-in. Only a `.d.tl` can claim it, the docs do not show
--- the line, and a module the program holds under the name of a binding that declares no table is told by name.
--
-- TODO: judge the calls the checker could not type (a call has no callee in [`Checked.callees`] where its callee is `invalid`: a
-- value an error already reported, a call through one; a `-- untyped: call` marker holds each at its line, and the
-- build's compile with the new checker ([`internal.build.pipeline`]) refuses a module with a call that has none), once the
-- `-- checked:` markers that leave them untyped are gone. Each of these calls follows from a marked `checked` finding, so
-- the marker is bookkeeping of that one and no gap of its own: each later pull request that removes a `checked` finding
-- removes the `untyped` marker on its line with it. The build's
-- compile declares the bindings of C from the declarations it derives of the headers, as the tree checks do, so their calls are
-- judged.
local AnalysisSchema = require("internal.build.analysis_schema")
local Ast = require("lang.ast")
local BuildCodes = require("internal.build.build_codes")
local type Driver = require("internal.build.driver")
local GenSyscalls = require("internal.build.gen_syscalls")
local Lexer = require("lang.lexer")
local Rules = require("internal.build.contract_rules")
local Node = require("internal.build.syntax_node")
local Positions = require("internal.build.positions")
local Report = require("internal.build.syntax_report")
local String = require("cosmic.string")
local Types = require("lang.types")

local type Subject = Report.Subject

local record SyntaxContracts
  --- What the check of a module found.
  record Result
    --- Every breach, in source order, at its place in the text the tree was read from ([`Driver.filed`] places it in the file).
    problems: {Driver.Problem}
    --- What is wrong of the module that no place in it is at fault for, a line that names the file each: an exemption no
    --- rule needed, a table of C bindings the program lost.
    unplaced: {string}
    --- The exemptions it found use for, one `<table> <file>:<function>` each, sorted: an entry of the tables that no check
    --- needs is stale.
    used: {string}
    --- How many places each rule judged, by rule: `calls` (rule 1), `functions` (2 to 5), `exports` (10), `wrappers` (11), `readings` (6),
    --- `casts` (7), `types` (8), `modes` (9). A rule that judged nothing over a tree of some size reads nothing.
    sites: {string: integer}
    --- The calls the checker gave no function (the callee is `invalid`) and that are no `require`, in the order of the
    --- program: calls no rule judged, which `untyped` markers hold ([`internal.build.ceilings`]).
    untyped: {Driver.Problem}
  end

  --- The breaches of the discipline in `subject`, a module of cosmic's own tree that was checked with its types kept.
  --- `given` is the exemptions to hold it to in place of the tree's own. `declared` is the modules the build's sources
  --- declare tables of C bindings, which the contract holds besides the ones the generator derives.
  ---
  --- `errors` is given for a module the checker refused, whose declarations lowered without error: every error it has. Such
  --- a module has places with no type, where a rule would judge what it cannot see, so only the breaches that rest on typed
  --- code are told. A breach is kept when its line is in a top-level statement, and no top-level statement on that line holds
  --- an error, a node typed `invalid` or a call the checker gave no function. A statement like that is where the next
  --- edit goes, and what a rule reads of a place lies in the place's own statement or in the declarations. `untyped` is
  --- then empty and no stale exemption is told, since a rule that skipped a place used none there.
  ---
  --- `private` says the module is private to its directory ([`SyntaxContracts.is_private`]): its exports are the
  --- package's own and no API, so rule 10 does not hold them.
  check: function(subject: Subject, given?: Rules.Exemptions, declared?: {string}, errors?: {Driver.Problem},
                  private?: boolean): Result

  --- The modules of `index` that are declarations of a table of C bindings: a declaration that holds the line
  --- [`analysis_schema.binding_tag`], which `check` holds the calls of besides the ones the generator derives.
  declared_in: function(index: Driver.Index): {string}

  --- Whether `file`, a module of `index`, is private to its directory, as [`internal.build.positions`]'s `reach` tells: some
  --- importers may not require it. A module of a directory below the top ([`cosmic/web/request.tl`]), or of a top-level
  --- directory with an `init.tl`, that says neither `--- @public` nor `--- @tree`, and one of an `internal/` directory, are; a module
  --- at the top, or of a top-level directory with no `init.tl` (a namespace), is not. cosmic's own `internal/cosmic/` is
  --- the library's to every module of the tree, as `reach` takes it, and so is held.
  is_private: function(index: Driver.Index, file: string): boolean

  --- Whether the discipline holds the file: every module and main of the tree, not its tests, examples or declarations.
  applies: function(file: string): boolean

  --- The names of [`Result.sites`].
  mut rules: {string}
end

SyntaxContracts.rules = { "calls", "functions", "exports", "wrappers", "readings", "casts", "types", "modes" }

function SyntaxContracts.declared_in(index: Driver.Index): {string}
  local out: mut {string} = {}
  for _, source in ipairs(index.sources) do
    if source.dialect == "decl" and AnalysisSchema.declares_binding(source.text) then
      out[#out + 1] = source.module
    end
  end
  return out
end

--- The entries ([`Positions.entries`]) of each index [`SyntaxContracts.is_private`] is asked of, which a build asks of
--- each module in turn, with how many sources the index held then: an index given more sources since is read again.
local record Entries
  count: integer
  entries: {string: string}
end
local entries_of: mut {Driver.Index: Entries} = setmetatable({}, { __mode = "k" })

function SyntaxContracts.is_private(index: Driver.Index, file: string): boolean
  local text = ""
  for _, source in ipairs(index.sources) do
    if source.filename == file then text = source.text end
  end
  local kept = entries_of[index]
  if kept == nil or kept.count ~= #index.sources then
    local files: mut {string} = {}
    for _, source in ipairs(index.sources) do
      files[#files + 1] = source.filename
    end
    kept = { count = #index.sources, entries = Positions.entries(files) }
    entries_of[index] = kept
  end
  return Positions.reach(file, kept.entries, function(): boolean
    return AnalysisSchema.declares_open(text)
  end) ~= nil
end

function SyntaxContracts.applies(file: string): boolean
  return Rules.applies(AnalysisSchema.kind_of(file), false)
end

-- Types ------------------------------------------------------------------------------------------------------------

local function tag_of(t: Types.Type?): string
  if t == nil then
    return ""
  end
  return t.tag
end

--- Whether `t` is `wanted`, or a union with a member that is.
local function holds(t: Types.Type?, wanted: string): boolean
  if t == nil then
    return false
  end
  if tostring(t.tag) == wanted then
    return true
  end
  if (t.tag == "union") then
    if wanted == "nil" and t.nilable then
      return true
    end
    for _, member in ipairs(t.members) do
      if holds(member, wanted) then
        return true
      end
    end
  end
  return false
end

--- Whether a value of type `t` can be nil: a union with nil, or `any`.
local function admits_nil(t: Types.Type?): boolean
  -- A type that failed to lower (`invalid`, with its error reported) may be anything: it is taken for what the fork read.
  return holds(t, "nil") or holds(t, "any") or holds(t, "invalid")
end

--- The list of a function that answers its value alone or a failure with its reason and errno (`(T) | (nil, string,
--- integer)`, as the bindings of C are declared): the failure's, whose slots the rules read as those of a `T?, string,
--- integer` function's; nil for any other two lists.
local function failure_list(f: Types.Type): Types.Alt?
  if not ((f.tag == "fn")) or #f.rets ~= 2 then
    return nil
  end
  for i, alt in ipairs(f.rets) do
    local other = f.rets[3 - i]
    local first = alt.items[1]
    if other ~= nil and #other.items == 1 and other.tail == nil and first ~= nil and #alt.items >= 3 and
        (tag_of(first) == "nil" or tag_of(first) == "false") and tag_of(alt.items[2]) == "string" and
        tag_of(alt.items[3]) == "integer" then
      return alt
    end
  end
  return nil
end

--- Whether `t` is [`cosmic.failure`]'s `Failure`.
local function is_failure_record(t: Types.Type?): boolean
  local decl = Report.decl_of(t)
  return decl ~= nil and decl.module == "cosmic.failure" and #decl.names == 1 and decl.names[1] == "Failure"
end

--- How the failure that a list of a function's results may be begins: "nil" or "false" where `first`, the first result,
--- is that and `second` is a [`cosmic.failure`] record, and "" for a list that is none. The failure must be the named
--- `Failure` itself, not an optional or an alias of a union.
local function failure_head(first: Types.Type?, second: Types.Type?): string
  local head = tag_of(first)
  return if (head == "nil" or head == "false") and is_failure_record(second) then head else "" end
end

--- How a function type that returns a value or a failure begins its failure ([`failure_head`]): "nil" for
--- `(T) | (nil, Failure)`, "false" for `(true) | (false, Failure)`, an effect, wherever the failure's list stands, and
--- for one that may fail in both ways; "" for any other function.
local function failure_union(f: Types.Type?): string
  local found = ""
  if f ~= nil and (f.tag == "fn") and #f.rets > 1 then
    for _, alt in ipairs(f.rets) do
      local head = failure_head(alt.items[1], alt.items[2])
      if head ~= "" and found ~= "false" then
        found = head
      end
    end
  end
  return found
end

--- The results a function type declares, the repeated one last, and whether the list ends in a repeated one: for one that
--- answers its value alone or a failure, the failure's list ([`failure_list`]); nil where it returns one of other lists.
local function results_of(f: Types.Type?): {Types.Type}?, boolean
  if f == nil or not ((f.tag == "fn")) then
    return nil, false
  end
  local alt = if #f.rets == 1 then f.rets[1] else failure_list(f) end
  if alt == nil then
    return nil, false
  end
  local out: mut {Types.Type} = {}
  for _, item in ipairs(alt.items) do
    out[#out + 1] = item
  end
  local tail = alt.tail
  if tail ~= nil then
    out[#out + 1] = tail
  end
  return out, tail ~= nil
end

--- Whether results declared as `members` make a fallible function.
local function fallible_results(members: {Types.Type}): boolean
  if #members < 2 or tag_of(members[2]) ~= "string" then
    return false
  end
  return tag_of(members[1]) == "boolean" or tag_of(members[1]) == "false" or admits_nil(members[1])
end

--- Whether a callee's type is a fallible function's.
local function fallible_type(f: Types.Type?): boolean
  local members = results_of(f)
  return members ~= nil and fallible_results(members)
end

--- Whether a callee's one result is a `Failure?` ([`cosmic.failure`]): the failure of an effect with no value, which a
--- statement drops.
local function lone_failure(f: Types.Type?): boolean
  local members, variadic = results_of(f)
  if members == nil or variadic or #members ~= 1 then
    return false
  end
  local t = members[1]!
  if not ((t.tag == "union")) or not t.nilable or #t.members == 0 then
    return false
  end
  for _, member in ipairs(t.members) do
    if not is_failure_record(member) then
      return false
    end
  end
  return true
end

--- How many results a function type declares; 0 when it is not known.
local function result_count(f: Types.Type?): integer
  local members = results_of(f)
  return if members ~= nil then #members else 0 end
end

--- Element `position` of `list`, a position taken from its bounds or from a walk that visited it.
local function nth<T>(list: {T}, position: integer): T
  return (must(list[position], "a position is within the list"))
end

--- The value kept under `key` in `map`, a key set before it is read.
local function known<K is Key, V>(map: {K: V}, key: K): V
  return (must(map[key], "the key was set before it is read"))
end

--- The count of parameters a call must give: those up to the last that is not omittable.
local function required(f: Types.Fn): integer
  local n = #f.params
  while n > 0 and nth(f.params, n).omittable == true do
    n = n - 1
  end
  return n
end

-- Nodes ------------------------------------------------------------------------------------------------------------

local function is_call(n: Ast.Node): boolean
  return (n.kind == "Call") or (n.kind == "MethodCall")
end

--- Whether `n` is a call of the global `require`, which the checker gives no function and no rule judges.
local function is_require(n: Ast.Node): boolean
  if (n.kind == "Call") then
    local callee = n.callee
    return (callee.kind == "Name") and callee.text == "require" and callee.binding == nil
  end
  return false
end

local function is_function(n: Ast.Node): boolean
  return (n.kind == "LocalFunction") or (n.kind == "Function") or (n.kind == "FunctionLit") or (n.kind == "Method")
end

--- What the rules read of a function: its parameters, return list and body.
local record Parts
  params: {Ast.Param}
  rets: Ast.Rets?
  body: Ast.Block
end

local function parts_of(n: Ast.Node): Parts?
  if (n.kind == "LocalFunction") then
    return { params = n.fn.params, rets = n.fn.rets, body = n.fn.body }
  elseif (n.kind == "Function") then
    return { params = n.fn.params, rets = n.fn.rets, body = n.fn.body }
  elseif (n.kind == "FunctionLit") then
    return { params = n.fn.params, rets = n.fn.rets, body = n.fn.body }
  elseif (n.kind == "Method") then
    return { params = n.params, rets = n.rets, body = n.body }
  end
  return nil
end

--- How a callee or a function's owner reads in a message: [`Fs.read`], `h:digest`, `helper`.
local function spelled(e: Ast.Node?): string
  if e == nil then
    return "a call"
  elseif (e.kind == "Name") then
    return e.text
  elseif (e.kind == "Field") then
    return spelled(e.object) .. "." .. e.name
  elseif (e.kind == "MethodCall") then
    return spelled(e.object) .. ":" .. e.name
  end
  return "a call"
end

--- The callee of a call as a message spells it.
local function callee_text(n: Ast.Node): string
  if (n.kind == "Call") then
    return spelled(n.callee)
  end
  return spelled(n)
end

local function arguments_of(n: Ast.Node): {Ast.Exp}
  if (n.kind == "Call") then
    return n.args
  elseif (n.kind == "MethodCall") then
    return n.args
  end
  return {}
end

--- A walk of the tree kept for every rule to read: the nodes in source order, each one's parent and children by id.
local record Index
  order: {Ast.Node}
  parent: {integer: Ast.Node}
  kids: {integer: {Ast.Node}}
  --- The start of the last node that starts inside each node, by id: where a name a statement binds takes effect.
  last_start: {integer: integer}
end

local function index_of(subject: Subject): Index
  local order: mut {Ast.Node} = {}
  local parent: mut {integer: Ast.Node} = {}
  local kids: mut {integer: {Ast.Node}} = {}
  Node.walk(subject.chunk, function(n: Ast.Node)
    order[#order + 1] = n
    local children = Node.children(n)
    kids[Node.base(n).id] = children
    for _, child in ipairs(children) do
      parent[Node.base(child).id] = n
    end
  end)
  -- A node stands before all it holds, so from the last back each has the answer of its children.
  local tokens = subject.chunk.tokens
  local last_start: mut {integer: integer} = {}
  for i = #order, 1, -1 do
    local base = Node.base(nth(order, i))
    local last = math.max(last_start[base.id] or 0, nth(tokens.offset, base.first))
    last_start[base.id] = last
    local above = parent[base.id]
    if above ~= nil then
      local id = Node.base(above).id
      last_start[id] = math.max(last_start[id] or 0, last)
    end
  end
  return { order = order, parent = parent, kids = kids, last_start = last_start }
end

--- What `n` declares where it declares a record, interface or class.
local function with_members(n: Ast.Node): Node.Declared?
  local held = Node.declared(n)
  if held ~= nil and (held.kind == "record" or held.kind == "interface" or held.kind == "class") then
    return held
  end
  return nil
end

--- The name of a function for a message and the exemption tables: a named function's own, a method as `Class:method`
--- under the declarations it is nested in.
local function function_name(index: Index, n: Ast.Node): string
  if (n.kind == "LocalFunction") then
    return n.name.name
  elseif (n.kind == "Function") then
    local names: mut {string} = {}
    for _, part in ipairs(n.path) do
      names[#names + 1] = part.text
    end
    return table.concat(names, ".")
  elseif (n.kind == "Method") then
    local names: mut {string} = {}
    local above = index.parent[Node.base(n).id]
    while above ~= nil do
      local holder = with_members(above)
      if holder == nil then
        break
      end
      table.insert(names, 1, holder.name.name)
      above = index.parent[Node.base(above).id]
    end
    return table.concat(names, ".") .. ":" .. n.name.name
  end
  return "a function literal"
end

--- Whether a function has a name of its own.
local function is_named(n: Ast.Node): boolean
  return (n.kind == "LocalFunction") or (n.kind == "Function") or (n.kind == "Method")
end

--- Every function literal a top-level statement binds, by what it is bound to: `f` in `f = function`, `R.g` in
--- `R.g = function`, and `t.g` in `local t = { g = function ... end }`.
local function bound_names(subject: Subject): {integer: string}
  local out: mut {integer: string} = {}
  --- The function literals of the items of a table constructor bound to `name`, as `name.key`.
  local function items(name: string, table_node: Ast.Table)
    for _, item in ipairs(table_node.items) do
      if (item.kind == "Named") then
        local held = item.value
        if (held.kind == "FunctionLit") then
          out[Node.base(held).id] = name .. "." .. item.name
        end
      elseif (item.kind == "Keyed") then
        local key, held = item.key, item.value
        if (key.kind == "String") and (held.kind == "FunctionLit") then
          out[Node.base(held).id] = name .. "." .. key.value
        end
      end
    end
  end
  local function bind(name: string, value: Ast.Exp?)
    if value == nil or name == "a call" then
      return
    end
    if (value.kind == "FunctionLit") then
      out[Node.base(value).id] = name
    elseif (value.kind == "Table") then
      items(name, value)
    end
  end
  for _, statement in ipairs(subject.chunk.body.stats) do
    if (statement.kind == "Assign") then
      for i, target in ipairs(statement.targets) do
        bind(spelled(target), statement.values[i])
      end
    elseif (statement.kind == "Local") then
      for i, b in ipairs(statement.bindings) do
        bind(b.name, statement.values[i])
      end
    end
  end
  return out
end

--- The name the exemption tables key the code of every node under (by id): a named function's own, under the named function
--- around it (`outer.inner`); what a top-level statement binds a literal to; and the name around it for any other node.
local function scope_names(index: Index, bound: {integer: string}): {integer: string}
  local out: mut {integer: string} = {}
  for _, n in ipairs(index.order) do
    local above = index.parent[Node.base(n).id]
    local within = ""
    if above ~= nil then
      within = known(out, Node.base(above).id)
    end
    local name = within
    local bound_name = bound[Node.base(n).id]
    if is_named(n) then
      local own = function_name(index, n)
      if within == "" then
        name = own
      else
        name = within .. "." .. own
      end
    elseif bound_name ~= nil then
      name = bound_name
    end
    out[Node.base(n).id] = name
  end
  return out
end

--- The token a problem of a node is told at: the name a call calls (the last token of any other callee), the operator of a
--- binary or cast operation, the first token of anything else.
local function token_of(n: Ast.Node): integer
  if (n.kind == "Call") then
    return Node.base(n.callee).last
  elseif (n.kind == "MethodCall") then
    return Node.base(n.object).last + 2
  elseif (n.kind == "Binary") then
    return Node.base(n.left).last + 1
  elseif (n.kind == "Cast") then
    return Node.base(n.value).last + 1
  end
  return Node.base(n).first
end

local function is_empty_string(n: Ast.Node): boolean
  return (n.kind == "String") and n.value == ""
end

local function is_failure(n: Ast.Node, effect: boolean): boolean
  if (n.kind == "Nil") then
    return true
  end
  return effect and (n.kind == "Boolean") and not n.value
end

local NEVER_NIL_BINARY <const>: {string: boolean} = {
  [".."] = true, ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true,
  ["=="] = true, ["~="] = true, ["<"] = true, [">"] = true, ["<="] = true, [">="] = true,
}

local NEVER_NIL_UNARY <const>: {string: boolean} = { ["#"] = true, ["not"] = true, ["-"] = true }

local NEVER_NIL_TAGS <const>: {string: boolean} = {
  string = true, integer = true, number = true, boolean = true, ["true"] = true, ["false"] = true, array = true, map = true,
  fn = true,
}

--- Whether a name's type cannot be nil: a string, number, boolean, collection, function, enum, record or class.
local function never_nil_type(t: Types.Type?): boolean
  if t == nil then
    return false
  end
  if NEVER_NIL_TAGS[t.tag] == true then
    return true
  end
  if (t.tag == "named") and not t.value then
    local kind = t.decl.kind
    return kind == "record" or kind == "class" or kind == "enum"
  end
  return false
end

--- Whether an expression cannot be nil: a literal, a constructor, an operator whose result is never nil, or a name the
--- checker typed as something that cannot be.
local function never_nil(subject: Subject, n: Ast.Node): boolean
  if (n.kind == "String") or (n.kind == "Integer") or (n.kind == "Float") or (n.kind == "Boolean") or (n.kind == "Table") or (n.kind == "FunctionLit") then
    return true
  elseif (n.kind == "Name") then
    return never_nil_type(subject.types[Node.base(n).id])
  elseif (n.kind == "Binary") then
    return NEVER_NIL_BINARY[n.op] == true
  elseif (n.kind == "Unary") then
    return NEVER_NIL_UNARY[n.op] == true
  end
  return false
end

--- The exemptions a check found use for, by table, `"file:function"` each: one never used names nothing it excuses.
local record Used
  exempt: mut {string: boolean}
  parsing: mut {string: boolean}
  casts: mut {string: boolean}
  modes: mut {string: boolean}
end

--- The state one check keeps for its rules.
local record Run
  subject: Subject
  index: Index
  exemptions: Rules.Exemptions
  --- The modules the sources of the build declare tables of C bindings ([`SyntaxContracts.declared_in`]), beside the ones
  --- the generator derives.
  declared: {string}
  --- Whether the module is private to its directory, which rule 10 does not hold.
  private: boolean
  used: Used
  mut problems: mut {Driver.Problem}
  --- The functions told that their reason is no string ([`not_a_string`]), by name, as [`dotted`] reads it.
  mistyped: mut {string: boolean}
  unplaced: mut {string}
  sites: mut {string: integer}
  --- The name the exemption tables key the code of each node under, by id.
  mut scopes: {integer: string}
  --- The first token of each `function M.R.f(...)` statement, by its path.
  statics: mut {string: integer}
end

local function judged(run: Run, rule: string)
  run.sites[rule] = (run.sites[rule] or 0) + 1
end

--- Files the breach `code` at the token `at`: `msg` says what is wrong and `fix` what to write.
local function report(run: Run, code: BuildCodes.Code, at: integer, msg: string, fix: string)
  table.insert(run.problems, BuildCodes.problem(code, run.subject.chunk.tokens, at, at, msg, fix))
end

local function callee_fn(run: Run, call: Ast.Node): Types.Type?
  return run.subject.callees[Node.base(call).id]
end

-- Rules 2 to 5 -----------------------------------------------------------------------------------------------------

--- Every return statement that belongs to the function with `body` itself, not to a function nested in it.
local function returns_of(run: Run, body: Ast.Block): {Ast.Return}
  local out: mut {Ast.Return} = {}
  local function go(n: Ast.Node)
    if (n.kind == "Return") then
      out[#out + 1] = n
    end
    for _, child in ipairs(known(run.index.kids, Node.base(n).id)) do
      if not is_function(child) then
        go(child)
      end
    end
  end
  go(body)
  return out
end

--- The types a return list declares: nil where it declares none, or is one of several lists, or names a narrowing.
local function declared_results(run: Run, rets: Ast.Rets?): {Types.Type}?
  if rets == nil or #rets.lists ~= 1 then
    return nil
  end
  local out: mut {Types.Type} = {}
  for _, item in ipairs(rets.lists[1]) do
    local t = run.subject.types[item.id]
    if t == nil then
      return nil
    end
    out[#out + 1] = t
  end
  return out
end

--- A name with its method colon read as a dot: `M.R:f` and `M.R.f` are one field.
local function dotted(name: string): string
  return (name:gsub(":", "."))
end

--- Reports that the reason of the function `name`, declared at the token `at`, is no `string`.
local function not_a_string(run: Run, at: integer, name: string)
  run.mistyped[dotted(name)] = true
  report(run, "reason_not_string", at, name .. ": a failure's reason is exactly a string; this second result is not",
    "declare it `string`, and return \"\" for it on success")
end

--- Rules 2 to 5 over a function [`check_function`] found fallible: `declared` its results, `effect` whether the first is
--- a boolean, `value` whether it admits nil.
local function rules_2_to_5(run: Run, fn: Ast.Node, parts: Parts, stand_in: boolean, declared: {Types.Type},
                            effect: boolean, value: boolean, name: string)
  local rets = assert(parts.rets)
  local at = token_of(fn)
  local second = declared[2]
  if tag_of(second) ~= "string" then
    -- A boolean beside a count (`boolean, integer`) is two results, not a failure; beside a value that admits nil, an
    -- integer is an error code standing where the reason belongs.
    if (value and tag_of(second) == "integer") or holds(second, "string") then
      not_a_string(run, at, name)
    end
    return
  end
  -- A variadic tail (`T | nil, string...`) is as many slots as a caller cares to bind.
  if (#declared > 2 or rets.variadic[1] == true) and not stand_in then
    report(run, "failure_extra_result", at, name .. ": a fallible function answers two results and nothing in a third",
      "fold it into the reason or a structured error record (only cosmic.sys answers an errno)")
    return
  end
  local returns = returns_of(run, parts.body)
  local all_values = #returns > 0
  for _, r in ipairs(returns) do
    local exps = r.values
    -- A stand-in hands a binding's result on as the names it bound: three, or four where the binding
    -- answers a fourth that only a failure fills (`spawn`'s stage).
    local e1, e2, e3, e4 = exps[1], exps[2], exps[3], exps[4]
    local handed_on = stand_in and e1 ~= nil and e2 ~= nil and e3 ~= nil and (#exps == 3 or #exps == 4) and
      (e1.kind == "Name") and (e2.kind == "Name") and (e3.kind == "Name") and (e4 == nil or e4.kind == "Name")
    if e1 ~= nil and e2 ~= nil and not handed_on and not is_empty_string(e2) and not is_failure(e1, effect) then
      local head = if effect then "false" else "nil" end
      report(run, "failure_with_value", Node.base(r).first,
        name .. ": a failure answers " .. head .. " beside its reason, never a value",
        "return " .. head .. " beside the reason; a success's reason is \"\"")
    end
    if #exps ~= 2 or e1 == nil or e2 == nil or not is_empty_string(e2) or not never_nil(run.subject, e1) then
      all_values = false
    end
  end
  if value and all_values then
    report(run, "failure_never", at, name .. ": every return answers a value, so the declared failure never happens",
      "return the value alone")
  end
end

--- How a return list that declares a value or a failure begins its failure, as [`failure_union`] tells it of a function
--- type.
local function declared_failure(run: Run, rets: Ast.Rets?): string
  local types = run.subject.types
  local found = ""
  if rets ~= nil and #rets.lists > 1 then
    for i, list in ipairs(rets.lists) do
      local first, second = list[1], list[2]
      -- `(nil, Failure...)` may hold no record, and so is no failure's list.
      local repeated = rets.variadic[i] == true and #list == 2
      if first ~= nil and second ~= nil and not repeated then
        local head = failure_head(types[first.id], types[second.id])
        if head ~= "" and found ~= "false" then
          found = head
        end
      end
    end
  end
  return found
end

--- Whether the return `r` of a function whose failure begins with `head` ([`declared_failure`]) cannot be that failure:
--- its first value is never nil, and where the failure begins with `false` and another value follows, never false.
local function never_fails(run: Run, r: Ast.Return, head: string): boolean
  local first = r.values[1]
  if first == nil or not never_nil(run.subject, first) then
    return false
  end
  if head == "nil" or #r.values == 1 then
    return true
  end
  if (first.kind == "Boolean") then
    return first.value
  end
  local tag = tag_of(run.subject.types[Node.base(first).id])
  return tag ~= "" and tag ~= "boolean" and tag ~= "false" and tag ~= "invalid"
end

--- The node that takes the value of `n` as it is, and the child of it that gives the value: past parentheses, an arm of an
--- `if` expression, and the right of an `and` or an `or`.
local function taker(run: Run, n: Ast.Node): Ast.Node?, Ast.Node
  local at = n
  local above = run.index.parent[Node.base(at).id]
  while above ~= nil do
    local passes = (above.kind == "Paren") or (above.kind == "IfExp") or ((above.kind == "ExpArm") and above.value == at) or
      ((above.kind == "Binary") and (above.op == "and" or above.op == "or") and above.right == at)
    if not passes then
      break
    end
    at = above
    above = run.index.parent[Node.base(at).id]
  end
  return above, at
end

--- Whether the parameter of the call `call` that its argument `given` lands in is an `any`, and the type of the
--- parameter after it, which a second result lands in: nil where there is none, or `given` is not the last argument.
local function lands_in_any(run: Run, call: Ast.Node, given: Ast.Node): boolean, Types.Type?
  local f = callee_fn(run, call)
  if f == nil or not ((f.tag == "fn")) then
    return false, nil
  end
  -- A method call's receiver is the first parameter.
  local receiver = if (call.kind == "MethodCall") then 1 else 0 end
  local args = arguments_of(call)
  for i, held in ipairs(args) do
    if held == given then
      local param, spare = f.params[i + receiver], f.params[i + receiver + 1]
      return tag_of(if param ~= nil then param.type else f.rest end) == "any",
        if i == #args and spare ~= nil then spare.type else nil end
    end
  end
  return false, nil
end

--- Whether `n` is put in a place whose type is declared elsewhere. It is not where `n` is called on the spot, where an `any`
--- parameter takes it, or where a `local` with no type written binds it, alone or in a table. A field that a statement
--- stores into counts as declared, also where the table is of such a `local`.
-- TODO: tell a parameter typed by a type parameter (`id(function() ... end)`, `ipairs({ ... })`), which declares no failure
-- of its own, once [`Checked.callees`] keeps the generic function a call took beside the instance of it.
local function in_typed_place(run: Run, n: Ast.Node): boolean
  local above, at = taker(run, n)
  if above == nil then
    return true
  elseif (above.kind == "Local") then
    for i, value in ipairs(above.values) do
      if value == at then
        return above.types[i] ~= nil
      end
    end
  elseif (above.kind == "Named") or (above.kind == "Keyed") or (above.kind == "Positional") then
    local constructor = run.index.parent[Node.base(above).id]
    return constructor == nil or in_typed_place(run, constructor)
  elseif (above.kind == "Call") and above.callee == at then
    return false
  elseif is_call(above) then
    local any, _ = lands_in_any(run, above, at)
    return not any
  end
  return true
end

--- Whether a slot declares the signature of `fn`, and so the failure that `fn` need never return: an interface that the
--- record or class of `fn` lists, the field of a value that `function v.get(...)` stores into, or the typed place a
--- function literal is put in.
local function fills_slot(run: Run, fn: Ast.Node): boolean
  local lowered = run.subject.lowered
  if (fn.kind == "FunctionLit") then
    return in_typed_place(run, fn)
  elseif (fn.kind == "Method") then
    local above = run.index.parent[Node.base(fn).id]
    local owner = if above ~= nil then lowered.decls[Node.base(above).id] else nil end
    return owner ~= nil and Report.declaring(owner, fn.name.name) ~= nil
  elseif (fn.kind == "Function") and #fn.path == 2 then
    local entry = lowered.entries[run.subject.scoped.resolved[nth(fn.path, 1).id] or 0]
    local owner = if entry ~= nil then entry.decl else nil end
    return owner == nil or Report.declaring(owner, nth(fn.path, 2).text) ~= nil
  end
  return false
end

--- Rule 5 over a function that declares a failure that begins with `head` ([`declared_failure`]): where no return can be
--- it, the declared failure never happens.
local function check_union_function(run: Run, fn: Ast.Node, parts: Parts, head: string)
  judged(run, "functions")
  if fills_slot(run, fn) then
    return
  end
  local returns = returns_of(run, parts.body)
  if #returns == 0 then
    return
  end
  for _, r in ipairs(returns) do
    if not never_fails(run, r, head) then
      return
    end
  end
  local name = function_name(run.index, fn)
  local key = run.subject.file .. ":" .. known(run.scopes, Node.base(fn).id)
  if run.exemptions.exempt[key] ~= nil then
    run.used.exempt[key] = true
    return
  end
  local lists: {{Ast.RType}} = if parts.rets ~= nil then parts.rets.lists else {} end
  local alone = #lists == 2 and (#nth(lists, 1) == 1 or #nth(lists, 2) == 1)
  -- The checker takes a class for any interface it has the shape of, listed or not: only a list tells it here.
  report(run, "failure_never", token_of(fn), name .. ": every return answers a value, so the declared failure never happens",
    (if alone then "return the value alone" else "declare only what it returns" end) ..
      (if (fn.kind == "Method") then ", or list the interface that declares it (`local class C is I`)" else "" end))
end

--- Rules 2 to 5, over one function's declared results and returns. A stand-in for a [`cosmic.sys`] binding keeps the
--- binding's third slot, so rule 5 does not read it, nor does rule 2 read a return that hands the binding's whole result on,
--- errno and all.
local function check_function(run: Run, fn: Ast.Node, parts: Parts, stand_in: boolean)
  local rets = parts.rets
  local head = declared_failure(run, rets)
  if head ~= "" then
    check_union_function(run, fn, parts, head)
    return
  end
  local declared = declared_results(run, rets)
  if rets == nil or declared == nil or #declared < 2 then
    return
  end
  local effect = tag_of(declared[1]) == "boolean"
  local value = admits_nil(declared[1])
  if not effect and not value then
    return
  end
  judged(run, "functions")
  local file = run.subject.file
  local name = function_name(run.index, fn)
  local scope = known(run.scopes, Node.base(fn).id)
  local key = file .. ":" .. scope
  if run.exemptions.exempt[key] == nil then
    rules_2_to_5(run, fn, parts, stand_in, declared, effect, value, name)
    return
  end
  -- An exempt function is judged whole and its problems dropped: the entry is used only where a rule refused it, so an
  -- entry for a function that keeps the discipline is told stale.
  local before = #run.problems
  rules_2_to_5(run, fn, parts, stand_in, declared, effect, value, name)
  if #run.problems > before then
    run.used.exempt[key] = true
    for i = #run.problems, before + 1, -1 do
      table.remove(run.problems, i)
    end
  end
end

-- Rule 1 -----------------------------------------------------------------------------------------------------------

--- Whether `call` is a call of the global `assert` or `must` (`e!`), which returns what it is given and is no failure of its own: the fork
--- read its type as an overloaded function and judged none.
local function is_assert(call: Ast.Node): boolean
  if (call.kind == "Call") then
    local callee = call.callee
    return (callee.kind == "Name") and (callee.text == "assert" or callee.text == "must") and callee.binding == nil
  end
  return false
end

--- Whether a call hands its last argument's reason on: `assert` or `must` (`e!`), or a callee whose required, not variadic parameters end
--- exactly where the argument's results do, with a `string` for the reason to land in.
local function takes_reason(run: Run, call: Ast.Node, count: integer): boolean
  if (call.kind == "Call") then
    local callee = call.callee
    if (callee.kind == "Name") and (callee.text == "assert" or callee.text == "must") and callee.binding == nil then
      return true
    end
  end
  local f = callee_fn(run, call)
  if f == nil or not ((f.tag == "fn")) or f.rest ~= nil then
    return false
  end
  -- A method call's receiver is the first parameter.
  local slot = count + 1 + (if (call.kind == "MethodCall") then 1 else 0 end)
  local final = arguments_of(call)[count]
  local last = slot - 2
  if final ~= nil then
    last = last + result_count(callee_fn(run, final))
  end
  if last ~= #f.params or required(f) < last then
    return false
  end
  local param = f.params[slot]
  return param ~= nil and tag_of(param.type) == "string"
end

--- Every place a call keeps all of its results: the last expression of a list bound to more names than it has expressions,
--- the last value of a return, and the last argument of a call that takes a reason.
local function keeping(run: Run): {integer: boolean}
  local kept: mut {integer: boolean} = {}
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Local") then
      if #n.values > 0 and #n.bindings > #n.values then
        kept[Node.base(assert(n.values[#n.values])).id] = true
      end
    elseif (n.kind == "Assign") then
      if #n.values > 0 and #n.targets > #n.values then
        kept[Node.base(assert(n.values[#n.values])).id] = true
      end
    elseif (n.kind == "Return") then
      if #n.values > 0 then
        kept[Node.base(assert(n.values[#n.values])).id] = true
      end
    elseif is_call(n) then
      local args = arguments_of(n)
      local final = args[#args]
      if final ~= nil and takes_reason(run, n, #args) then
        kept[Node.base(final).id] = true
      end
    end
  end
  return kept
end

--- Whether a parameter of type `t` has a [`cosmic.failure`] record land in it: `Failure`, or `Failure?`.
local function takes_failure(t: Types.Type?): boolean
  if t ~= nil and (t.tag == "union") then
    for _, member in ipairs(t.members) do
      if is_failure_record(member) then
        return true
      end
    end
  end
  return is_failure_record(t)
end

--- Whether `n` is only tested: it is a condition, the left of an `and`, or an operand of
--- `not`, of `is`, or of a comparison with `nil`, itself or through what hands its value on ([`taker`]).
local function is_tested(run: Run, n: Ast.Node): boolean
  local above, at = taker(run, n)
  if above == nil then
    return false
  elseif (above.kind == "Arm") or (above.kind == "ExpArm") or (above.kind == "While") or (above.kind == "Repeat") then
    return above.cond == at
  elseif (above.kind == "Unary") then
    return above.op == "not"
  elseif (above.kind == "IsTest") then
    return true
  elseif (above.kind == "Binary") then
    if above.op == "and" then
      return true
    elseif above.op == "or" then
      return is_tested(run, above)
    end
    local other = if above.left == at then above.right else above.left end
    return (above.op == "==" or above.op == "~=") and (other.kind == "Nil")
  end
  return false
end

--- Where the value read alone from `call`, a call of a `(T) | (nil, Failure)` function, loses its failure with no one
--- told, as the words of a problem; "" where the checker holds the value to a test, or the failure is handed on beside it.
local function unread(run: Run, call: Ast.Node): string
  local above, at = taker(run, call)
  if above == nil then
    return ""
  elseif (above.kind == "Binary") then
    -- `if f() or g() then` tests the nil, as `if f() then` does.
    return if above.op == "or" and not is_tested(run, above) then "`or` drops it and goes on with what is on its right" else "" end
  elseif not is_call(above) or is_assert(above) then
    return ""
  end
  local any, spare = lands_in_any(run, above, at)
  if any and not (at == call and (takes_failure(spare) or tag_of(spare) == "any")) then
    return callee_text(above) .. " takes `any`, so nothing tests the value for nil"
  end
  return ""
end

--- Every call standing alone as a statement.
local function standing(run: Run): {integer: boolean}
  local out: mut {integer: boolean} = {}
  for _, n in ipairs(run.index.order) do
    if (n.kind == "CallStat") then
      out[Node.base(n.call).id] = true
    end
  end
  return out
end

--- Whether a call is of a method of a record some module names quiet (`quieted`).
local function is_quiet(run: Run, call: Ast.Node): boolean
  local object: Ast.Exp?
  local name: string?
  if (call.kind == "Call") then
    local callee = call.callee
    if (callee.kind == "Field") then
      object, name = callee.object, callee.name
    end
  elseif (call.kind == "MethodCall") then
    object, name = call.object, call.name
  end
  if object == nil or name == nil then
    return false
  end
  local decl = Report.decl_of(run.subject.types[Node.base(object).id])
  if decl == nil then
    return false
  end
  local owner = Report.owner_of(run.subject.program, decl)
  if owner == nil then
    return false
  end
  local entry = Rules.quiet_entries()[owner.module .. " " .. owner.path]
  return entry ~= nil and entry.methods[name] == true
end

--- The record each table of C bindings is, by declaration, to its module's name: the tables the new checker types from the
--- declarations of the modules the build derives from their headers ([`internal.build.gen_syscalls`]'s `targets`, which a project's
--- binary carries) and from those the sources of the build declare a binding (`run.declared`,
--- [`SyntaxContracts.declared_in`]).
local function binding_tables(run: Run): {Types.Decl: string}
  local out: mut {Types.Decl: string} = {}
  local names: mut {string} = {}
  for _, target in ipairs(GenSyscalls.targets) do
    names[#names + 1] = target.path
  end
  for _, name in ipairs(run.declared) do
    names[#names + 1] = name
  end
  for _, name in ipairs(names) do
    local root = Report.root_of(run.subject.program, name)
    if root ~= nil then
      out[root] = name
    elseif run.subject.program.modules[name] ~= nil then
      -- A program without the module (it requires none, or `external` leaves it untyped) has no calls to judge; one
      -- that holds it as something that is no table has lost it from the contract, which must be told.
      table.insert(run.unplaced, string.format("%s: %s is a table of C bindings, but the program holds a module of " ..
          "that name that declares no table: its calls are no longer held to the contract", run.subject.file, name))
    end
  end
  return out
end

--- The functions stored into a field of a table of C bindings, which return in the binding's own shape: the table is known by
--- the type the checker gave the field's owner, whatever the owner is called.
local function stand_ins(run: Run): {integer: boolean}
  local tables = binding_tables(run)
  local out: mut {integer: boolean} = {}
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Assign") then
      for i, target in ipairs(n.targets) do
        local stored = n.values[i]
        if (target.kind == "Field") and stored ~= nil and (stored.kind == "FunctionLit") then
          local decl = Report.decl_of(run.subject.types[Node.base(target.object).id])
          if decl ~= nil and tables[decl] ~= nil then
            out[Node.base(stored).id] = true
          end
        end
      end
    end
  end
  return out
end

-- Rule 6 -----------------------------------------------------------------------------------------------------------

--- The string methods that read a message for what it says, rule 6's concern: a caller that finds, matches, or cuts a
--- reason is parsing it.
local INSPECTING <const>: {string: boolean} = { find = true, match = true, gmatch = true, sub = true, byte = true }

local COMPARING <const>: {string: boolean} = {
  ["=="] = true, ["~="] = true, ["<"] = true, ["<="] = true, [">"] = true, [">="] = true,
}

--- Functions that return the text they are given, reshaped: a read through one is a read of the text itself.
local RESHAPING <const>: {string: boolean} = { lower = true, upper = true }

--- Whether a value of type `t` may be a string, which alone can be a reason or have the methods of the `string` library.
local function may_be_text(t: Types.Type?): boolean
  return t == nil or holds(t, "string") or holds(t, "any") or holds(t, "invalid")
end

--- The types whose values are never equal to a text.
local NO_TEXT <const>: {string: boolean} = { boolean = true, ["true"] = true, ["false"] = true, integer = true, number = true }

--- Whether no value of type `t` is ever equal to a text. False for a type that is not known.
local function never_text(t: Types.Type?): boolean
  if t ~= nil and (t.tag == "union") then
    for _, member in ipairs(t.members) do
      if not never_text(member) then
        return false
      end
    end
    return true
  end
  return NO_TEXT[tag_of(t)] == true
end

--- The function of the `string` library `e` is, and "" for any other: `string.find`, or a local that holds it and that
--- nothing assigns, by the id of its binding in `kept`.
local function string_function(subject: Subject, kept: {integer: string}, e: Ast.Exp): string
  if (e.kind == "Paren") then
    return string_function(subject, kept, e.inner)
  elseif (e.kind == "Field") then
    local object = e.object
    return if (object.kind == "Name") and object.text == "string" and object.binding == nil then e.name else "" end
  elseif (e.kind == "Name") then
    return kept[subject.scoped.resolved[e.id] or 0] or ""
  end
  return ""
end

--- The locals that hold a function of the `string` library (`local sf = string.find`), by the id of the binding.
local function string_locals(run: Run): {integer: string}
  local out: mut {integer: string} = {}
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Local") then
      for i, b in ipairs(n.bindings) do
        local value, var = n.values[i], run.subject.scoped.vars[b.id]
        local held = if value ~= nil then string_function(run.subject, out, value) else "" end
        if held ~= "" and var ~= nil and not var.assigned then
          out[b.id] = held
        end
      end
    end
  end
  return out
end

--- What the text of `n` is read from, past what hands a text on: the names, fields and indexes in `(err)`, `tostring(err)`,
--- `err!`, `err:lower()`, `err:gsub("\n", " ")`, `err or ""` and the arms of an `if` expression. A value made any other way,
--- a new message (`"get: " .. err`) among them, is read from none.
local function sources_of(subject: Subject, kept: {integer: string}, n: Ast.Node?): {Ast.Exp}
  local out: mut {Ast.Exp} = {}
  local function go(at: Ast.Node?)
    if at == nil then
      return
    elseif (at.kind == "Name") or (at.kind == "Field") or (at.kind == "Index") then
      out[#out + 1] = at
    elseif (at.kind == "Paren") then
      go(at.inner)
    elseif (at.kind == "Binary") then
      if at.op == "or" then
        go(at.left)
      end
      if at.op == "or" or at.op == "and" then
        go(at.right)
      end
    elseif (at.kind == "IfExp") then
      for _, arm in ipairs(at.arms) do
        go(arm.value)
      end
      go(at.else_value)
    elseif (at.kind == "MethodCall") then
      if (RESHAPING[at.name] == true and #at.args == 0) or at.name == "gsub" then
        go(at.object)
      end
    elseif (at.kind == "Call") then
      local callee = at.callee
      if is_assert(at) or ((callee.kind == "Name") and callee.text == "tostring" and callee.binding == nil) then
        go(at.args[1])
      else
        local name = string_function(subject, kept, callee)
        if RESHAPING[name] == true or name == "gsub" then
          go(at.args[1])
        end
      end
    end
  end
  go(n)
  return out
end

--- Whether `n` is what a reason may be compared with: `""` or `nil`, or one of the two words every wait returns,
--- [`Poll.TIMEOUT`] and [`Poll.CANCELLED`], which a caller tells a deadline or a cancel from a failure by.
local function neutral(n: Ast.Node): boolean
  if (n.kind == "Nil") or is_empty_string(n) then
    return true
  end
  if (n.kind == "Field") then
    local object = n.object
    return (object.kind == "Name") and object.text == "Poll" and (n.name == "TIMEOUT" or n.name == "CANCELLED")
  end
  return false
end

--- The string functions that take a pattern after the text: a reason in its place is searched for, and so compared.
local SEARCHING <const>: {string: boolean} = { find = true, match = true, gmatch = true, gsub = true }

--- Whether the second result of the call `n`, a `gsub`'s count of what it found, is kept: bound to a name that begins with no `_`,
--- or selected. A count that goes on with the text, returned or passed or put in a list, is not taken for kept: `gsub` is
--- called for the text there, and its count comes along unasked.
local function count_kept(run: Run, n: Ast.Node): boolean
  local above = run.index.parent[Node.base(n).id]
  if above == nil then
    return false
  elseif (above.kind == "Local") then
    local b = above.bindings[#above.values + 1]
    return above.values[#above.values] == n and b ~= nil and not String.starts_with(b.name, "_")
  elseif (above.kind == "Assign") then
    local target = above.targets[#above.values + 1]
    return above.values[#above.values] == n and target ~= nil and not ((target.kind == "Name") and String.starts_with(target.text, "_"))
  elseif (above.kind == "Call") then
    local callee, which = above.callee, above.args[1]
    return (callee.kind == "Name") and callee.text == "select" and callee.binding == nil and above.args[2] == n and
      not (which ~= nil and (which.kind == "Integer") and which.value == 1)
  end
  return false
end

--- Whether `n`, a length, is only asked for being 0 (`#err > 0`, `(#err) >= 1`, `1 > #err`), which tells no more than whether
--- there is a reason.
local function asks_if_empty(run: Run, n: Ast.Node): boolean
  local at = n
  local above = run.index.parent[Node.base(n).id]
  while above ~= nil and (above.kind == "Paren") do
    at = above
    above = run.index.parent[Node.base(at).id]
  end
  if above == nil or not ((above.kind == "Binary")) or COMPARING[above.op] ~= true then
    return false
  end
  local first = above.left == at
  local other = if first then above.right else above.left end
  if not ((other.kind == "Integer")) then
    return false
  end
  local op = above.op
  return other.value == 0 or
    (other.value == 1 and (if first then op == ">=" or op == "<" else op == "<=" or op == ">" end))
end

--- Whether `e` reads the `message` of a [`cosmic.failure`] record.
local function is_failure_message(subject: Subject, e: Ast.Exp): boolean
  local object: Ast.Exp? = nil
  if (e.kind == "Field") then
    if e.name == "message" then object = e.object end
  elseif (e.kind == "Index") then
    local key = e.key
    if (key.kind == "String") and key.value == "message" then object = e.object end
  end
  if object == nil then return false end
  local t = subject.types[Node.base(object).id]
  if t ~= nil and (t.tag == "union") then
    for _, member in ipairs(t.members) do
      if is_failure_record(member) then return true end
    end
    return false
  end
  return is_failure_record(t)
end

--- The values whose content `n` reads: `err` in `err:find(...)`, `string.match(err, ...)`, `err == "timeout"`,
--- `text:find(err)`, `seen[err]`, `{ [err] = true }`, `#err`, `err:len()`, and in a `gsub` whose count is kept, each through what
--- [`sources_of`] sees past. Which of them hold a reason is the caller's to decide.
local function inspected(run: Run, kept: {integer: string}, n: Ast.Node): {Ast.Exp}
  local out: mut {Ast.Exp} = {}
  local function add(e: Ast.Node?)
    for _, source in ipairs(sources_of(run.subject, kept, e)) do
      out[#out + 1] = source
    end
  end
  --- A call of the string function `name` on `text`, with `pattern` after it.
  local function called(name: string, text: Ast.Exp?, pattern: Ast.Exp?)
    if INSPECTING[name] == true or (name == "gsub" and count_kept(run, n)) or
        (name == "len" and not asks_if_empty(run, n)) then
      add(text)
    end
    if SEARCHING[name] == true then
      add(pattern)
    end
  end
  if (n.kind == "Binary") then
    -- Whether two failures say the same is asked of both, and what either says is not.
    local same = (n.op == "==" or n.op == "~=") and is_failure_message(run.subject, n.left) and
      is_failure_message(run.subject, n.right)
    if COMPARING[n.op] == true and not same then
      -- `why == false` reads no text of a `string | boolean`.
      local types = run.subject.types
      if not neutral(n.right) and not never_text(types[Node.base(n.right).id]) then
        add(n.left)
      end
      if not neutral(n.left) and not never_text(types[Node.base(n.left).id]) then
        add(n.right)
      end
    end
  elseif (n.kind == "MethodCall") then
    -- A method of a record that is named as one of the library's is none.
    if may_be_text(run.subject.types[Node.base(n.object).id]) then
      called(n.name, n.object, n.args[1])
    end
  elseif (n.kind == "Call") then
    called(string_function(run.subject, kept, n.callee), n.args[1], n.args[2])
  elseif (n.kind == "Unary") then
    if n.op == "#" and not asks_if_empty(run, n) then
      add(n.operand)
    end
  elseif (n.kind == "Index") or (n.kind == "Keyed") then
    add(n.key)
  end
  return out
end

--- A value an inspection of a failure's reason reads, and the node that inspects it.
local record Reading
  read: Ast.Exp
  via: Ast.Node
end

--- One store into a binding, in source order: rule 6 follows a reason from where a fallible call stores it to where
--- another store into the same binding takes over.
local record Store
  at: integer
  --- The end of the block the store stands in: after it, the store may not have run.
  ends: integer
  --- Whether a fallible call's reason is what the binding is given.
  reason: boolean
  --- What else the binding is given (`local a = err`, `local a = t.e or ""`): it holds a reason where one of them does.
  from: {Ast.Exp}
end

--- One store into a field: a fallible call's reason, or what else it is given, as of a [`Store`].
local record FieldStore
  reason: boolean
  from: {Ast.Exp}
end

--- A block's end, as one offset: the end of the source for the module's own block.
local function block_end(subject: Subject, block: Ast.Block): integer
  local tokens = subject.chunk.tokens
  if tokens.kind[block.close] == "$EOF$" then
    return math.maxinteger
  end
  return Lexer.offset(tokens, block.close)
end

--- The index of the value a statement binds to a fallible call's reason: 2 in `local v, err = f()`; nil when the
--- statement binds none.
local function reason_slot(run: Run, values: {Ast.Exp}, count: integer): integer?
  local last = values[#values]
  if last == nil or count <= #values or not is_call(last) then
    return nil
  end
  if not fallible_type(callee_fn(run, last)) then
    return nil
  end
  return #values + 1
end

--- The binding a name reads, as the scope builder resolved it: the id of its local, or `global <name>` for a global.
local function binding_of(subject: Subject, name: Ast.Name): string
  local var = subject.scoped.resolved[name.id]
  if var == nil then
    return "global " .. name.text
  end
  return tostring(var)
end

--- What names the fields a program stores into: a field has a name for each record that its table may be, of the record
--- that declares it, or, where the table has no declared type, of the binding the table is reached from.
local record Fields
  subject: Subject
  --- A number for each declaration met, which two of one name in one module do not share.
  numbers: mut {Types.Decl: integer}
  mut count: integer
end

--- What names the table with the type `t`, once for each record that it may be: the record's declaration, or `place`,
--- "" for one unknown, where the type is no record. A record written in braces, or made for a table literal, is named by
--- both: two of the same fields are one to the checker, and one place may hold several, told apart by a tag.
local function tables_of(fields: Fields, t: Types.Type?, place: string): {string}
  local out: mut {string} = {}
  if t ~= nil and (t.tag == "union") then
    for _, member in ipairs(t.members) do
      for _, name in ipairs(tables_of(fields, member, place)) do
        out[#out + 1] = name
      end
    end
    return out
  end
  local decl = Report.decl_of(t)
  if decl == nil then
    return if place == "" then {} else { place } end
  end
  local number = fields.numbers[decl]
  if number == nil then
    fields.count = fields.count + 1
    number = fields.count
    fields.numbers[decl] = number
  end
  local record_name = "record " .. tostring(number)
  if not Types.shape_record(decl) and not Types.inferred_record(decl) then
    return { record_name }
  end
  return if place == "" then {} else { place .. " " .. record_name } end
end

--- The name of the field `name` of the table `owner` names. No key written in a source is likely to hold the separator.
local function field_of_table(owner: string, name: string): string
  return owner .. "\0" .. name
end

--- The names of the field `e` reads or stores into ([`Fields`]), and none where `e` is no field, or no name reaches its
--- table. A key written as a string (`t["e"]`) names the field as `t.e` does; any other key names none.
local function field_names_of(fields: Fields, e: Ast.Exp): {string}
  local object: Ast.Exp? = nil
  local name = ""
  if (e.kind == "Field") then
    object, name = e.object, e.name
  elseif (e.kind == "Index") then
    local key = e.key
    if (key.kind == "String") then
      object, name = e.object, key.value
    end
  end
  while object ~= nil do
    if (object.kind == "Paren") then
      object = object.inner
    elseif (object.kind == "Call") and is_assert(object) then
      object = object.args[1]
    else
      break
    end
  end
  local out: mut {string} = {}
  if object == nil then
    return out
  end
  local seen: mut {string: boolean} = {}
  local places: {string} = if (object.kind == "Name") then { binding_of(fields.subject, object) } else
    field_names_of(fields, object) end
  -- A table that no name reaches still has the records its type tells.
  for _, place in ipairs(if #places > 0 then places else { "" } end) do
    for _, owner in ipairs(tables_of(fields, fields.subject.types[Node.base(object).id], place)) do
      if seen[owner] == nil then
        seen[owner] = true
        out[#out + 1] = field_of_table(owner, name)
      end
    end
  end
  return out
end

--- How the value `e` ([`sources_of`]) reads in a message: `err`, `t.e`, `t["e"]`.
local function source_text(e: Ast.Exp): string
  if (e.kind == "Index") then
    local key = e.key
    return spelled(e.object) .. "[" .. (if (key.kind == "String") then ("%q"):format(key.value) else "..." end) .. "]"
  end
  return spelled(e)
end

--- Rule 6: a reason bound to a name or a field, or the `message` of a [`cosmic.failure`] record, is passed on, compared with `""`, or made part of a new message, never read
--- for what it says.
---
--- Every store into every binding the scope builder resolved is kept with the block it stands in, and an inspection
--- is flagged when the store it reads is a reason's. What is given another value alone (`local a = err`) holds
--- whatever that one does. A store that stands after the read is not seen, though a loop may come round to the read or
--- a function run later: whether it does is a matter of every way out of the loop, and a wrong guess refuses right code.
---
--- A field is followed by the record that declares it, whichever value of the record it is read on, or by the binding its
--- table is reached from where the table's type is no declaration; a store into a value of a union is one into each of its
--- records. No order is kept of its stores, since another function
--- may run any of them between: a field that one statement of the module gives a reason holds one everywhere in it.
---
--- A reason is not followed out of what one module's names and fields show, for good: into a parameter, a list or a key that
--- is not a written string, since each takes texts of any origin and code that reads one is right for the others; out of a
--- function that returns it alone; into a field that another module stores, that is read through an interface of its
--- record, or whose table has no declared type and a second name; or to a string function kept anywhere but in a local, or
--- reached through the library by another name. Each needs the whole program's flow to tell, and this check runs on a module at a time.
local function check_inspections(run: Run)
  -- TODO: follow the words `tostring` makes of a [`cosmic.failure`] record as its `message`, once the code that reads them
  -- (cosmic/agent/tools.tl, cosmic/tailnet/proxy.tl, and cmd/cosmic's agent.tl, mcp.tl and sandbox.tl) branches on the record.
  local subject = run.subject
  local index = run.index
  local tokens = subject.chunk.tokens
  local kept = string_locals(run)
  local fields: Fields = { subject = subject, numbers = {}, count = 0 }
  local stores: mut {string: mut {Store}} = {}
  local field_stores: mut {string: mut {FieldStore}} = {}
  --- The names of `field_stores`, in the order they were met.
  local met: mut {string} = {}
  local reads: mut {Reading} = {}
  --- Stores into `binding` from `at` on. A `local` or an assignment stores after its own right-hand side, which reads the
  --- store before it.
  local function store(binding: string, at: integer, ends: integer, reason: boolean, value: Ast.Exp?)
    local from = sources_of(subject, kept, value)
    local list = stores[binding] or {}
    stores[binding] = list
    list[#list + 1] = { at = at, ends = ends, reason = reason, from = from }
  end
  local function store_field(names: {string}, reason: boolean, value: Ast.Exp?)
    local from = sources_of(subject, kept, value)
    if not reason and #from == 0 then
      return
    end
    for _, name in ipairs(names) do
      local list = field_stores[name] or {}
      if field_stores[name] == nil then
        met[#met + 1] = name
      end
      field_stores[name] = list
      list[#list + 1] = { reason = reason, from = from }
    end
  end
  --- What names the table that a constructor makes where its type alone does not ([`tables_of`]), by the constructor's id:
  --- the binding or the fields it is given to. A node comes after those around it, so each is set before it is read.
  local places: mut {integer: {string}} = {}
  local function give(value: Ast.Exp?, given: {string})
    if value ~= nil and (value.kind == "Table") and #given > 0 then
      places[value.id] = given
    end
  end
  --- The fields that the table constructor `made` gives its table.
  local function construct(made: Ast.Table)
    local owners: mut {string} = {}
    for _, place in ipairs(places[made.id] or { "" }) do
      for _, owner in ipairs(tables_of(fields, subject.types[made.id], place)) do
        owners[#owners + 1] = owner
      end
    end
    for _, item in ipairs(made.items) do
      local name: string? = nil
      local value: Ast.Exp? = nil
      if (item.kind == "Named") then
        name, value = item.name, item.value
      elseif (item.kind == "Keyed") then
        local key = item.key
        if (key.kind == "String") then
          name, value = key.value, item.value
        end
      end
      if name ~= nil then
        local names: mut {string} = {}
        for _, owner in ipairs(owners) do
          names[#names + 1] = field_of_table(owner, name)
        end
        store_field(names, false, value)
        give(value, names)
      end
    end
  end
  local ending: mut {integer: integer} = {}
  for _, n in ipairs(index.order) do
    local id = Node.base(n).id
    local above = index.parent[id]
    local ends = math.maxinteger
    if above ~= nil then
      ends = known(ending, Node.base(above).id)
    end
    if (n.kind == "Block") then
      ends = block_end(subject, n)
      -- A `repeat` body's locals are in scope in its `until`, and a store of the body has run by then.
      if above ~= nil and (above.kind == "Repeat") then
        ends = Lexer.offset(tokens, above.last)
      end
    end
    ending[id] = ends
    if (n.kind == "Local") then
      local slot = reason_slot(run, n.values, #n.bindings)
      local after = known(index.last_start, id) + 1
      for i, b in ipairs(n.bindings) do
        store(tostring(b.id), after, ends, i == slot, n.values[i])
        give(n.values[i], { tostring(b.id) })
      end
    elseif (n.kind == "Assign") then
      local slot = reason_slot(run, n.values, #n.targets)
      local after = known(index.last_start, id) + 1
      for i, target in ipairs(n.targets) do
        if (target.kind == "Name") then
          store(binding_of(subject, target), after, ends, i == slot, n.values[i])
          give(n.values[i], { binding_of(subject, target) })
        else
          local names = field_names_of(fields, target)
          store_field(names, i == slot, n.values[i])
          give(n.values[i], names)
        end
      end
    elseif (n.kind == "Table") then
      construct(n)
    end
    local reading = inspected(run, kept, n)
    if #reading > 0 then
      local scope = known(run.scopes, id)
      local key = subject.file .. ":" .. scope
      if run.exemptions.parsing[key] == nil then
        for _, read in ipairs(reading) do
          reads[#reads + 1] = { read = read, via = n }
        end
      else
        run.used.parsing[key] = true
      end
    end
  end
  for _, list in pairs(stores) do
    table.sort(list, function(a: Store, b: Store): boolean
      return a.at < b.at
    end)
  end
  --- The fields that hold a reason, as far as they are known.
  local holding: mut {string: boolean} = {}
  --- Whether one of `from` holds a reason, or is the `message` of a [`cosmic.failure`] record, which is one wherever the
  --- record came from. A parameter, a loop variable and a local declared with no value hold none until
  --- a store gives them one. What a binding is given is read before the store, so this only looks back.
  local answers: mut {string: boolean} = {}
  local function holds_reason(from: {Ast.Exp}): boolean
    for _, e in ipairs(from) do
      local answer = false
      -- A test may have narrowed the value to one that is no text (`if e is integer`).
      if not may_be_text(subject.types[Node.base(e).id]) then
        answer = false
      elseif is_failure_message(subject, e) then
        answer = true
      elseif (e.kind == "Name") then
        local at = nth(tokens.offset, Node.base(e).first)
        local binding = binding_of(subject, e)
        -- Every store in a closed block that copies a name asks again, so a run of them would ask twice as often each:
        -- one answer for each binding and place keeps it linear.
        local key = binding .. "@" .. tostring(at)
        local known_answer = answers[key]
        if known_answer ~= nil then
          answer = known_answer
        else
          local list = stores[binding] or {}
          -- The stores are in order: `last` is the last of them that stands before the read.
          local last, past = 0, #list + 1
          while past - last > 1 do
            local middle = (last + past) // 2
            if nth(list, middle).at <= at then
              last = middle
            else
              past = middle
            end
          end
          for i = last, 1, -1 do
            local s = nth(list, i)
            answer = s.reason or holds_reason(s.from)
            -- A store in an inner block that has closed may not have run: what came before it may be read too.
            if answer or s.ends >= at then
              break
            end
          end
          answers[key] = answer
        end
      else
        for _, name in ipairs(field_names_of(fields, e)) do
          answer = answer or holding[name] == true
        end
      end
      if answer then
        return true
      end
    end
    return false
  end
  -- A field may be given what another holds, in any order: each round adds the fields the last one shows to hold a reason.
  local grew = #met > 0
  while grew do
    grew = false
    answers = {}
    for _, name in ipairs(met) do
      for _, s in ipairs(known(field_stores, name)) do
        if holding[name] ~= true and (s.reason or holds_reason(s.from)) then
          holding[name] = true
          grew = true
        end
      end
    end
  end
  answers = {}
  local flagged: mut {integer: boolean} = {}
  for _, pair in ipairs(reads) do
    local read, via = pair.read, pair.via
    judged(run, "readings")
    if flagged[Node.base(via).id] ~= true and holds_reason({ read }) then
      flagged[Node.base(via).id] = true
      report(run, "reason_parsed", token_of(via), source_text(read) .. ": a failure's reason is read for what it says",
        "answer a failure with meaning in a shape of its own (a value, a field, a record), not a message to parse")
    end
  end
end

-- Rule 7 -----------------------------------------------------------------------------------------------------------

--- Every binding a top-level `local` gives the raw module the core hands this chunk, `select(2, ...)`, and that nothing
--- assigns after, by the id of its binding.
local function handed_bindings(subject: Subject): {integer: boolean}
  local out: mut {integer: boolean} = {}
  for _, statement in ipairs(subject.chunk.body.stats) do
    if (statement.kind == "Local") then
      for i, b in ipairs(statement.bindings) do
        local e = statement.values[i]
        local var = subject.scoped.vars[b.id]
        if e ~= nil and (e.kind == "Call") and var ~= nil and not var.assigned then
          local callee = e.callee
          local first, second = e.args[1], e.args[2]
          if (callee.kind == "Name") and callee.text == "select" and #e.args == 2 and first ~= nil and (first.kind == "Integer") and
              first.value == 2 and second ~= nil and (second.kind == "Vararg") then
            out[b.id] = true
          end
        end
      end
    end
  end
  return out
end

--- Rule 7: every cast in a function `casts` does not name, but for the top level's cast of the raw module the core hands the
--- chunk (`local extra: any = select(2, ...)`, then `extra as raw_hash`, where nothing assigns `extra`): a
--- chunk's arguments have no type Teal can give them.
local function check_casts(run: Run)
  local handed = handed_bindings(run.subject)
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Cast") then
      judged(run, "casts")
      local scope = known(run.scopes, Node.base(n).id)
      local operand: Ast.Exp = n.value
      while (operand.kind == "Paren") do
        operand = operand.inner
      end
      local key = run.subject.file .. ":" .. scope
      if scope == "" and (operand.kind == "Name") and handed[run.subject.scoped.resolved[operand.id] or 0] == true then
        -- the raw module, handed to the chunk
        local _ = operand
      elseif run.exemptions.casts[key] ~= nil then
        run.used.casts[key] = true
      else
        report(run, "cast_unproved", token_of(n),
          (if scope == "" then "the top level" else scope end) .. ": a cast tells the checker what it could not prove",
          "tighten the declaration, narrow with `is`, or name the function in internal/build/contract_rules.tl's casts with " ..
            "the reason")
      end
    end
  end
end

--- The members of a record, interface or class.
local function members_of(n: Ast.Node): {Ast.Member}
  local held = with_members(n)
  return if held ~= nil then held.members else {} end
end

-- Rules 10 and 11 --------------------------------------------------------------------------------------------------

--- One function a module exports: its name as a caller spells it (`M.f`, `M.Reader:read`) and the type the checker gave it.
local record Exported
  name: string
  type: Types.Fn
  --- The first token of what declares it.
  token: integer
end

--- `key` under `path`, as a caller spells it: `M.f`, `M:f`, or `f` alone at the top of a module that returns a constructor.
local function joined(path: string, key: string, method: boolean): string
  if path == "" then
    return key
  end
  return path .. (if method then ":" else "." end) .. key
end

--- Every function the declaration `root` the module returns holds, and every record declared inside it, by its exported
--- name, in source order: the function-typed fields of a record or interface, and the methods of a class.
local function exported_functions(run: Run): {Exported}
  local out: mut {Exported} = {}
  local subject = run.subject
  local root = Report.root_of(subject.program, subject.lowered.module)
  if root == nil then
    return out
  end
  -- The module's name for its value is the one its last statement returns (`return Zip`, or `return m` for a local typed as
  -- the record), as a caller spells a member.
  local statements = subject.chunk.body.stats
  local last = statements[#statements]
  local first = if last ~= nil and (last.kind == "Return") then last.values[1] else nil end
  local spelling = root.names[1]
  if spelling == nil then
    return out
  end
  if first ~= nil and (first.kind == "Name") then
    spelling = first.text
  end
  for _, n in ipairs(run.index.order) do
    local decl = subject.lowered.decls[Node.base(n).id]
    if decl ~= nil and decl.module == root.module and decl.names[1] == root.names[1] and
        (decl.kind == "record" or decl.kind == "interface" or decl.kind == "class" or decl.kind == "userdata") then
      local prefix = spelling
      if #decl.names > 1 then
        prefix = spelling .. "." .. table.concat(decl.names, ".", 2)
      end
      -- The functions written `function M.f(...)` are the declaration's statics, not fields of its values.
      local statics = subject.program.statics[decl] or {}
      local static_names: mut {string} = {}
      for static in pairs(statics) do
        static_names[#static_names + 1] = static
      end
      table.sort(static_names)
      for _, static in ipairs(static_names) do
        local f = known(statics, static).type
        if (f.tag == "fn") then
          out[#out + 1] = { name = joined(prefix, static, false), type = f, token = run.statics[prefix .. "." .. static] or Node.base(n).first }
        end
      end
      for _, member in ipairs(members_of(n)) do
        local at = Node.base(member).first
        if (member.kind == "FieldDecl") then
          -- A field of a function type is a function the module exports, written as the type or as a name that stands for
          -- it (`local type F = function(...)`, then `spread: F`): the type the checker gave the field is the one judged.
          -- A union of function types holds each function the field may be.
          local f = subject.types[Node.base(member.type).id]
          local held: mut {Types.Type} = {}
          if f ~= nil and (f.tag == "fn") then
            held[1] = f
          elseif f ~= nil and (f.tag == "union") then
            for _, member_type in ipairs(f.members) do
              held[#held + 1] = member_type
            end
          end
          for _, one in ipairs(held) do
            if (one.tag == "fn") then
              out[#out + 1] = { name = joined(prefix, member.name.name, false), type = one, token = at }
            end
          end
        elseif (member.kind == "Method") then
          local f = subject.types[Node.base(member).id]
          if f ~= nil and (f.tag == "fn") then
            out[#out + 1] = { name = joined(prefix, member.name.name, true), type = f, token = at }
          end
        end
      end
    end
  end
  return out
end

--- Rule 10, over every exported function's declared results. A module private to its directory exports to its package
--- alone, which is no API, so the rule does not hold it.
local function check_exports(run: Run, exported: {Exported})
  if run.private then
    return
  end
  local file = run.subject.file
  local said: mut {string: boolean} = {}
  for _, e in ipairs(exported) do
    local members, variadic = results_of(e.type)
    local results = members or {}
    local many = #results >= 2 or (variadic and #results >= 1)
    judged(run, "exports")
    if many and not fallible_results(results) then
      local key = file .. ":" .. e.name
      if run.exemptions.exempt[key] ~= nil then
        run.used.exempt[key] = true
      elseif said[key] ~= true then
        -- A field that may be one of several functions is told once.
        said[key] = true
        if #results == 2 and not variadic and (tag_of(results[1]) == "boolean" or admits_nil(results[1])) and
            holds(results[2], "string") then
          -- A value and its reason once the reason is a string: no record is missing.
          if run.mistyped[dotted(e.name)] ~= true then not_a_string(run, e.token, e.name) end
          continue
        end
        report(run, "results_not_a_record", e.token, e.name .. ": an exported function answers one result, or a value or an " ..
            "effect and its reason", "answer a record to hand back more")
      end
    end
  end
end

-- Rule 11 ----------------------------------------------------------------------------------------------------------

--- A function a module exports, and the node that defines it.
local record Defined
  node: Ast.Node
  exported: Exported
end

--- The function nodes that define the exported functions: a function statement named as one is exported (`function M.f`), and
--- so is a method of an exported class, and a literal or a local function a top-level statement stores into an exported
--- field (`M.f = f`, `local M: T = { f = f }`, `return { f = f }`).
local function exported_nodes(run: Run, exported: {Exported}): {Defined}
  local named: mut {string: Exported} = {}
  for _, e in ipairs(exported) do
    named[dotted(e.name)] = e
  end
  local locals: mut {string: Ast.Node} = {}
  local out: mut {Defined} = {}
  local function stored(value: Ast.Exp?, name: string)
    local e = named[name]
    if value == nil or e == nil then
      return
    end
    if (value.kind == "FunctionLit") then
      out[#out + 1] = { node = value, exported = e }
    elseif (value.kind == "Name") then
      local held = locals[value.text]
      if held ~= nil then
        out[#out + 1] = { node = held, exported = e }
      end
    end
  end
  local function fields_of(constructor: Ast.Table, prefix: string)
    for _, item in ipairs(constructor.items) do
      local key: string? = nil
      local value: Ast.Exp? = nil
      if (item.kind == "Named") then
        key, value = item.name, item.value
      elseif (item.kind == "Keyed") then
        local written = item.key
        if (written.kind == "String") then
          key, value = written.value, item.value
        end
      end
      if key ~= nil then
        if prefix == "" then
          stored(value, key)
        else
          stored(value, prefix .. "." .. key)
        end
      end
    end
  end
  for _, statement in ipairs(run.subject.chunk.body.stats) do
    if (statement.kind == "LocalFunction") then
      locals[statement.name.name] = statement
    elseif (statement.kind == "Function") then
      local e = named[dotted(function_name(run.index, statement))]
      if e ~= nil then
        out[#out + 1] = { node = statement, exported = e }
      end
    elseif (statement.kind == "Local") then
      for i, b in ipairs(statement.bindings) do
        local value = statement.values[i]
        if value ~= nil and (value.kind == "Table") then
          fields_of(value, b.name)
        elseif value ~= nil and (value.kind == "FunctionLit") then
          locals[b.name] = value
        else
          stored(value, b.name)
        end
      end
    elseif (statement.kind == "Assign") then
      for i, target in ipairs(statement.targets) do
        local value = statement.values[i]
        if value ~= nil and (value.kind == "Table") then
          fields_of(value, spelled(target))
        else
          stored(value, spelled(target))
        end
      end
    elseif (statement.kind == "Return") then
      local first = statement.values[1]
      if first ~= nil and (first.kind == "Table") then
        fields_of(first, "")
      end
    end
  end
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Method") then
      local e = named[dotted(function_name(run.index, n))]
      if e ~= nil then
        out[#out + 1] = { node = n, exported = e }
      end
    end
  end
  return out
end

--- The fallible C binding the body of a function calls itself, not from a function nested in it, as `module.name`; nil when it
--- calls none.
local function binding_call_in(run: Run, body: Ast.Block): string?
  local tables = binding_tables(run)
  local function go(n: Ast.Node): string?
    local object: Ast.Exp? = nil
    local name: string? = nil
    if (n.kind == "Call") then
      local callee = n.callee
      if (callee.kind == "Field") then
        object, name = callee.object, callee.name
      end
    elseif (n.kind == "MethodCall") then
      object, name = n.object, n.name
    end
    if object ~= nil and name ~= nil and fallible_type(callee_fn(run, n)) then
      local decl = Report.decl_of(run.subject.types[Node.base(object).id])
      local module = if decl ~= nil then tables[decl] else nil end
      if module ~= nil then
        return module .. "." .. name
      end
    end
    for _, child in ipairs(known(run.index.kids, Node.base(n).id)) do
      if not is_function(child) then
        local found = go(child)
        if found ~= nil then
          return found
        end
      end
    end
    return nil
  end
  return go(body)
end

--- Rule 11, over every exported function defined in this module: one that returns a bare boolean over a fallible call of a
--- binding of C has dropped the reason a caller needs.
local function check_wrappers(run: Run, defined: {Defined})
  local file = run.subject.file
  for _, d in ipairs(defined) do
    local results = results_of(d.exported.type) or {}
    if tag_of(results[1]) == "boolean" and not fallible_results(results) then
      judged(run, "wrappers")
      local parts = parts_of(d.node)
      local binding: string? = nil
      if parts ~= nil then
        binding = binding_call_in(run, parts.body)
      end
      if binding ~= nil then
        local key = file .. ":" .. d.exported.name
        if run.exemptions.exempt[key] ~= nil then
          run.used.exempt[key] = true
        else
          report(run, "binding_failure_dropped", token_of(d.node),
            d.exported.name .. ": calls " .. binding .. " itself and answers a bare boolean",
            "answer its failure too: boolean, string")
        end
      end
    end
  end
end

-- Rule 8 -----------------------------------------------------------------------------------------------------------

--- The record, interface or class a top-level `local` declares, by the name it binds.
local function top_records(subject: Subject): {string: Ast.Node}
  local out: mut {string: Ast.Node} = {}
  for _, statement in ipairs(subject.chunk.body.stats) do
    local held = with_members(statement)
    if held ~= nil and held.scope == "local" then
      out[held.name.name] = statement
    end
  end
  return out
end

--- The name the chunk's last statement returns (`return Zip`), when it returns one name, and the record that name holds: one
--- a `local record` of that name declares, or the one a top-level `local` of it is declared as (`local layout: Layout = {...}`).
local function returned(subject: Subject): string?, Ast.Node?
  local statements = subject.chunk.body.stats
  local last = statements[#statements]
  if last == nil or not ((last.kind == "Return")) then
    return nil, nil
  end
  local first = last.values[1]
  if first == nil or not ((first.kind == "Name")) then
    return nil, nil
  end
  local name = first.text
  local records = top_records(subject)
  if records[name] ~= nil then
    return name, records[name]
  end
  for _, statement in ipairs(statements) do
    if (statement.kind == "Local") and #statement.bindings == 1 and assert(statement.bindings[1]).name == name then
      local declared = statement.types[1]
      if declared ~= nil and (declared.kind == "TypeName") and #declared.path == 1 then
        return name, records[assert(declared.path[1])]
      end
    end
  end
  return name, nil
end

--- What follows `owner`'s name at the start of `field`, when `field` repeats it: the rest, empty for the name outright, or
--- starting with a capital. The case of the repeated part is not read, so `SQLiteHandle` repeats `Sqlite`; `Logger` does not
--- repeat `Log`.
local function repeated(owner: string, field: string): string?
  if field:sub(1, #owner):lower() ~= owner:lower() then
    return nil
  end
  local rest = field:sub(#owner + 1)
  if rest == "" or rest:match("^%u") ~= nil then
    return rest
  end
  return nil
end

--- Rule 8: a type the returned record declares, at any depth, whose name repeats the module's.
local function check_stutter(run: Run)
  local name, def = returned(run.subject)
  if name == nil or def == nil then
    return
  end
  local module_name: string = name
  local top: Ast.Node = def
  local function visit(path: string, at: Ast.Node)
    for _, member in ipairs(members_of(at)) do
      local held = Node.declared(member)
      if held ~= nil then
        local field = held.name.name
        judged(run, "types")
        local rest = repeated(module_name, field)
        if rest ~= nil then
          report(run, "type_stutter", Node.base(member).first,
            path .. "." .. field .. ": a type repeats its module's name, which every use already says",
            "call it " .. (if rest ~= "" then path .. "." .. rest else "by what it is" end))
        end
        visit(path .. "." .. field, member)
      end
    end
  end
  visit(module_name, top)
end

-- Rule 9 -----------------------------------------------------------------------------------------------------------

--- A string field of a record the chunk declares: where, and how its declaration reads (`Record.field`).
local record Declared
  path: string
  --- The first token of the field's type.
  token: integer
end

--- Whether a field declared as `t` holds a string and nothing else but nil: `string`, or `string | nil`.
local function stringish(t: Types.Type?): boolean
  if t == nil then
    return false
  end
  if t.tag == "string" then
    return true
  end
  if (t.tag == "union") then
    local only = t.members[1]
    return #t.members == 1 and only ~= nil and only.tag == "string"
  end
  return false
end

--- Every string field (`stringish`) of every option record (`Options`, `...Options`) the chunk declares at its top level,
--- nested ones included, by the record's declaration and then the field's name.
local function string_fields(run: Run): {Types.Decl: {string: Declared}}
  local out: mut {Types.Decl: mut {string: Declared}} = {}
  local subject = run.subject
  local function visit(path: string, at: Ast.Node)
    local decl = subject.lowered.decls[Node.base(at).id]
    for _, member in ipairs(members_of(at)) do
      if (member.kind == "FieldDecl") then
        if decl ~= nil and stringish(subject.types[Node.base(member.type).id]) and path:match("Options$") ~= nil then
          local own = out[decl] or {}
          own[member.name.name] = { path = path .. "." .. member.name.name, token = Node.base(member.type).first }
          out[decl] = own
        end
      else
        local held = with_members(member)
        if held ~= nil then
          visit(path .. "." .. held.name.name, member)
        end
      end
    end
  end
  local names: mut {string} = {}
  local records = top_records(subject)
  for name in pairs(records) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    visit(name, known(records, name))
  end
  return out
end

--- Rule 9: a string field of the module's own option records that the module compares with two or more literals other than
--- `""`.
---
--- A name holding a field's value is kept by the function that binds it -- a `local`, an assignment to one, or a local
--- function's parameter the value is passed to -- and read back from the innermost function around a use that binds that
--- name at all, so a same-named local elsewhere is not taken for it. Blocks within one function are not told apart. A value
--- read any other way is not followed: `o.x:match(...)` or `o.x:find(...)` telling modes apart, a lookup table keyed by it
--- (`handlers[o.x]`), a field of another record it is copied into, or a function that is not a local one (`R.f(o.x)`). Such a
--- mode goes unchecked rather than refused.
local function check_modes(run: Run)
  local declared = string_fields(run)
  if next(declared) == nil then
    return
  end
  local subject = run.subject
  local index = run.index
  -- Each local function by its name, for a call to bind its parameters.
  local functions: mut {string: Ast.Node} = {}
  -- The names each function binds, and those holding a field's value.
  local binds: mut {integer: mut {string: boolean}} = {}
  local holding: mut {integer: mut {string: Declared}} = {}
  local function bind(scope: Ast.Node, name: string?, field: Declared?)
    if name == nil then
      return
    end
    local own = binds[Node.base(scope).id] or {}
    own[name] = true
    binds[Node.base(scope).id] = own
    local held = holding[Node.base(scope).id] or {}
    if field ~= nil then
      held[name] = field
    end
    holding[Node.base(scope).id] = held
  end
  -- The functions around the node being visited, innermost last; the chunk itself is the first.
  local stack: mut {Ast.Node} = { subject.chunk }
  local function scope_binding(name: string): Ast.Node?
    for i = #stack, 1, -1 do
      local scoped = nth(stack, i)
      local own = binds[Node.base(scoped).id]
      if own ~= nil and own[name] == true then
        return scoped
      end
    end
    return nil
  end
  local literals: mut {Declared: mut {string: boolean}} = {}
  local function note(field: Declared, literal: Ast.Node?)
    if literal ~= nil and (literal.kind == "String") and literal.value ~= "" then
      local set = literals[field] or {}
      set[literal.value] = true
      literals[field] = set
    end
  end
  --- The field whose value `e` is, if any.
  local function field_of(e: Ast.Node?): Declared?
    local at = e
    while at ~= nil and (at.kind == "Paren") do
      at = at.inner
    end
    if at == nil then
      return nil
    elseif (at.kind == "Name") then
      local scope = scope_binding(at.text)
      local held = scope ~= nil and holding[Node.base(scope).id] or nil -- checked: and_ternary
      return (held ~= nil and held[at.text]) or nil
    elseif (at.kind == "Field") then
      local decl = Report.decl_of(subject.types[Node.base(at.object).id])
      local own: {string: Declared}? = nil
      if decl ~= nil then
        own = declared[decl]
      end
      if own == nil then
        return nil
      end
      return own[at.name]
    elseif (at.kind == "Binary") and at.op == "or" then
      local field = field_of(at.left)
      if field ~= nil then
        note(field, at.right)
      end
      return field
    end
    return nil
  end
  local function visit(n: Ast.Node)
    if (n.kind == "LocalFunction") then
      functions[n.name.name] = n
      bind(nth(stack, #stack), n.name.name, nil)
    end
    local parts = parts_of(n)
    if parts ~= nil then
      for _, param in ipairs(parts.params) do
        local pname = param.name
        if pname ~= nil then
          bind(n, pname.name, nil)
        end
      end
      stack[#stack + 1] = n
      for _, child in ipairs(known(index.kids, Node.base(n).id)) do
        visit(child)
      end
      stack[#stack] = nil
      return
    end
    if (n.kind == "Local") then
      for i, b in ipairs(n.bindings) do
        local field = field_of(n.values[i])
        bind(nth(stack, #stack), b.name, field)
        -- A name bound again to anything else holds no field from here.
        local held = holding[Node.base(nth(stack, #stack)).id]
        if field == nil and held ~= nil then
          held[b.name] = nil
        end
      end
    elseif (n.kind == "Assign") then
      for i, target in ipairs(n.targets) do
        local field = field_of(n.values[i])
        if field ~= nil and (target.kind == "Name") then
          local scope = scope_binding(target.text)
          if scope ~= nil then
            bind(scope, target.text, field)
          end
        end
      end
    elseif (n.kind == "Call") then
      local callee = n.callee
      local fn: Ast.Node? = nil
      if (callee.kind == "Name") then
        fn = functions[callee.text]
      end
      if fn ~= nil then
        local called = parts_of(fn)
        local params: {Ast.Param} = {}
        if called ~= nil then
          params = called.params
        end
        for i, argument in ipairs(n.args) do
          local field = field_of(argument)
          local param = params[i]
          local pname = if param ~= nil then param.name else nil end
          if field ~= nil and pname ~= nil then
            bind(fn, pname.name, field)
          end
        end
      end
    elseif (n.kind == "Binary") and (n.op == "==" or n.op == "~=") then
      local left, right = field_of(n.left), field_of(n.right)
      if left ~= nil then
        note(left, n.right)
      end
      if right ~= nil then
        note(right, n.left)
      end
    end
    for _, child in ipairs(known(index.kids, Node.base(n).id)) do
      visit(child)
    end
  end
  -- Twice, so a value passed to a function declared before the call that passes it is followed as one declared after.
  visit(subject.chunk)
  visit(subject.chunk)
  local fields: mut {Declared} = {}
  for field in pairs(literals) do
    fields[#fields + 1] = field
  end
  table.sort(fields, function(a: Declared, b: Declared): boolean
    return a.path < b.path
  end)
  for _, field in ipairs(fields) do
    local spelled_set: mut {string} = {}
    for literal in pairs(known(literals, field)) do
      spelled_set[#spelled_set + 1] = string.format("%q", literal)
    end
    table.sort(spelled_set)
    judged(run, "modes")
    local key = subject.file .. ":" .. field.path
    if #spelled_set >= 2 then
      if run.exemptions.modes[key] ~= nil then
        run.used.modes[key] = true
      else
        report(run, "modes_as_strings", field.token,
          field.path .. ": a string compared with " .. table.concat(spelled_set, ", ") .. " is a closed set of modes",
          "declare an enum, or name it in internal/build/contract_rules.tl's modes with why")
      end
    end
  end
end

-- The check ----------------------------------------------------------------------------------------------------------

--- An exemption `file`'s check never needed: its function is gone, or no longer does what the table excuses. No table may
--- name a function of internal/build/importer.tl, whatever module is checked: a test's tree stands a stub in for it, to be taken for
--- cosmic's own, and the stub has none of them, so the entry would be stale in every such tree.
local function stale(run: Run, name: string, exemptions: {string: string}, used: {string: boolean})
  local file = run.subject.file
  local prefix = file .. ":"
  local stubbed = "internal/build/importer.tl:"
  local keys: mut {string} = {}
  for key in pairs(exemptions) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    if String.starts_with(key, stubbed) then
      table.insert(run.unplaced, string.format("%s: contracts.%s names %s; no table may name a function of " ..
          "internal/build/importer.tl, which a test's tree stubs", file, name, key))
    elseif String.starts_with(key, prefix) and used[key] ~= true then
      table.insert(run.unplaced, string.format("%s: contracts.%s names %s, which no longer needs it; drop the entry",
        file, name, key))
    end
  end
end

--- The lines a breach may be told at in a module the checker refused with `errors` ([`SyntaxContracts.check`]): those of the
--- top-level statements that hold no error, no node typed `invalid` and no call without a function, less the lines a
--- statement that holds one shares with them.
local function sound_lines(run: Run, errors: {Driver.Problem}): {integer: boolean}
  local subject = run.subject
  local sound: mut {integer: boolean} = {}
  local unsound: mut {integer: boolean} = {}
  for _, statement in ipairs(subject.chunk.body.stats) do
    local base = Node.base(statement)
    local first, last = Report.line(subject, base.first), Report.line(subject, base.last)
    local tainted = false
    for _, e in ipairs(errors) do
      if e.y >= first and e.y <= last then
        tainted = true
      end
    end
    if not tainted then
      Ast.walk(statement, function(n: Ast.Node): boolean
        local t = subject.types[Node.base(n).id]
        if (t ~= nil and t.tag == "invalid") or (is_call(n) and callee_fn(run, n) == nil and not is_require(n)) then
          tainted = true
        end
        return not tainted
      end)
    end
    for line = first, last do
      if tainted then
        unsound[line] = true
      else
        sound[line] = true
      end
    end
  end
  for line in pairs(unsound) do
    sound[line] = nil
  end
  return sound
end

function SyntaxContracts.check(subject: Subject, given?: Rules.Exemptions, declared?: {string},
                               errors?: {Driver.Problem}, private?: boolean): SyntaxContracts.Result
  local run: Run = {
    subject = subject, index = index_of(subject), exemptions = given or Rules.own_exemptions(), declared = declared or {},
    private = private == true,
    used = { exempt = {}, parsing = {}, casts = {}, modes = {} }, problems = {}, unplaced = {}, sites = {}, scopes = {}, statics = {}, mistyped = {},
  }
  run.scopes = scope_names(run.index, bound_names(subject))
  for _, n in ipairs(run.index.order) do
    if (n.kind == "Function") then
      local names: mut {string} = {}
      for _, part in ipairs(n.path) do
        names[#names + 1] = part.text
      end
      run.statics[table.concat(names, ".")] = Node.base(n).first
    end
  end
  for _, rule in ipairs(SyntaxContracts.rules) do
    run.sites[rule] = 0
  end
  local kept, statements, stood = keeping(run), standing(run), stand_ins(run)
  local untyped: mut {Driver.Problem} = {}
  for _, n in ipairs(run.index.order) do
    if errors == nil and is_call(n) and callee_fn(run, n) == nil and not is_require(n) then
      local at = token_of(n)
      untyped[#untyped + 1] = BuildCodes.problem("call", subject.chunk.tokens, at, at,
        "a call the checker gave no function, which no rule of the discipline judged", "type what it calls through")
    end
    local head = if is_call(n) and not is_assert(n) then failure_union(callee_fn(run, n)) else "" end
    local fallible = head ~= "" or (is_call(n) and not is_assert(n) and fallible_type(callee_fn(run, n)))
    if fallible then
      judged(run, "calls")
    end
    if is_call(n) and not is_assert(n) and statements[Node.base(n).id] == true and lone_failure(callee_fn(run, n)) then
      judged(run, "calls")
      if not is_quiet(run, n) then
        report(run, "call_ignored", token_of(n), callee_text(n) .. ": its failure is ignored",
          "handle it, or discard it on purpose: local _ = ...")
      end
    elseif fallible and kept[Node.base(n).id] ~= true then
      if statements[Node.base(n).id] == true then
        if not is_quiet(run, n) then
          report(run, "call_ignored", token_of(n), callee_text(n) .. ": its failure is ignored",
            "handle it, or discard both results on purpose: local _, _ = ...")
        end
      elseif head == "nil" then
        -- A value read alone from `(T) | (nil, Failure)` is `T?`: bound or tested, its nil is the failure, the record left
        -- unread. An effect's lone `boolean` is no such value, and is held as a dropped slot.
        local why = unread(run, n)
        if why ~= "" then
          report(run, "failure_unread", token_of(n), callee_text(n) .. ": its failure is never read: " .. why,
            "bind both results and test the failure, or discard it on purpose: local v, _ = ...")
        end
      else
        report(run, "failure_dropped", token_of(n), callee_text(n) .. ": its error slot is dropped",
          "bind both results, wrap it in assert(...), or return it whole")
      end
    elseif is_function(n) then
      local parts = parts_of(n)
      if parts ~= nil then
        check_function(run, n, parts, stood[Node.base(n).id] == true)
      end
    end
  end
  local exported = exported_functions(run)
  check_exports(run, exported)
  check_wrappers(run, exported_nodes(run, exported))
  check_inspections(run)
  check_casts(run)
  check_stutter(run)
  check_modes(run)
  if errors ~= nil then
    local sound = sound_lines(run, errors)
    local told: mut {Driver.Problem} = {}
    for _, problem in ipairs(run.problems) do
      if sound[problem.y] == true then
        told[#told + 1] = problem
      end
    end
    run.problems = told
  else
    stale(run, "exempt", run.exemptions.exempt, run.used.exempt)
    stale(run, "parsing", run.exemptions.parsing, run.used.parsing)
    stale(run, "casts", run.exemptions.casts, run.used.casts)
    stale(run, "modes", run.exemptions.modes, run.used.modes)
  end
  table.sort(run.problems, function(a: Driver.Problem, b: Driver.Problem): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return a.msg < b.msg
  end)
  local used: mut {string} = {}
  local tables: {string: {string: boolean}} = {
    exempt = run.used.exempt, parsing = run.used.parsing, casts = run.used.casts, modes = run.used.modes,
  }
  for table_name, held in pairs(tables) do
    for key in pairs(held) do
      used[#used + 1] = table_name .. " " .. key
    end
  end
  table.sort(used)
  return { problems = run.problems, unplaced = run.unplaced, used = used, sites = run.sites, untyped = untyped }
end

return SyntaxContracts
