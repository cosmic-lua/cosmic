--- How the checker refuses a value: the fixes it writes for a type that is not the one wanted, and the parts it does not check yet.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Lexer = require("lang.lexer")
local Relation = require("lang.relation")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local Lookup = require("lang.check.members")
local type Type = Types.Type
local type Decl = Types.Decl
local type Code = Codes.Code
local type Ctx = Context.Ctx
local below = Context.below
local is_bool = Context.is_bool
local listed = Context.listed
local members_of = Context.members_of
local nilable = Context.nilable
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of

local record Refusals
  --- What the fix of a value that is none of the arms of a recursive alias adds, and what a table literal wanted as an
  --- interface is told in place of the generic fix, by the type (`<module> <name>`): the library's own advice for the type it
  --- declares, in words that name its functions.
  advice: mut {string: string}
end

Refusals.advice = {
  ["cosmic.json Json.Value empty"] = "write an empty array as `Json.array()`, which encodes as `[]`, and an empty object as a typed " ..
    "local (`local none: {string: Json.Value} = {}`): an unmarked empty table encodes as `{}`",
  ["cosmic.time Time.CivilFields"] = "write the literal where it is typed as the record that lists it: `local wall: Time.Wall = " ..
    "{ ... }`, or `Time.Civil`; for a date alone, `Time.parse_date(text, zone)` reads one",
  ["cosmic.json Json.Value"] = "for a record or a class of your own, call `Json.encode_any`, which takes any value",
  ["cosmic.sandbox.policy rules.Policy .promises"] = "a promise is a grant now: write `grants = { { calls = \"fork\" } }`, " ..
    "and read them with `Sandbox.calls(policy)`",
  ["cosmic.sandbox.policy rules.Policy .connect"] = "a host is a grant now: write " ..
    "`grants = { { connect = \"github.com:443\" } }`, and read them with `Sandbox.connects(policy)`",
  ["internal.cosmic.test_policy test_policy.Policy .promises"] = "a promise is a grant now: write " ..
    "`grants = { { calls = \"nest\" } }`",
  ["cosmic.fetch Fetch.Options .timeout"] = "it is `timeout_ns`, in nanoseconds: write " ..
    "`timeout_ns = Clock.seconds(30)`",
  ["cosmic.fetch Fetch.Options .any_status"] = "it is `fail_status`, true by default: write `fail_status = false` " ..
    "for `any_status = true`",
  ["cosmic.fetch Fetch .MOST_SECONDS"] = "it is `Fetch.MOST_TIMEOUT_NS`, in nanoseconds, not seconds",
  ["cosmic.csv Csv .read"] = "`cosmic.csv` opens no file: write `local CsvFile = require(\"cosmic.csv.file\")`, then `CsvFile.read(...)`",
  ["cosmic.csv Csv .load"] = "`cosmic.csv` opens no file: write `local CsvFile = require(\"cosmic.csv.file\")`, then `CsvFile.load(...)`",
  ["cosmic.json Json .read"] = "`cosmic.json` opens no file: write `local JsonFile = require(\"cosmic.json.file\")`, then `JsonFile.read(...)`",
  ["cosmic.json Json .read_object"] = "`cosmic.json` opens no file: write `local JsonFile = require(\"cosmic.json.file\")`, then `JsonFile.read_object(...)`",
  ["cosmic.json Json .read_array"] = "`cosmic.json` opens no file: write `local JsonFile = require(\"cosmic.json.file\")`, then `JsonFile.read_array(...)`",
  -- The names other languages give what these records have under another, which programs guess most.
  ["cosmic.json Json .parse"] = "`Json.decode(text)` reads JSON text: `local value, why = Json.decode(text)`",
  ["cosmic.json Json .stringify"] = "`Json.encode(value)` writes JSON text: `local text, why = Json.encode(value)`",
  ["cosmic.json Json .dumps"] = "`Json.encode(value)` writes JSON text: `local text, why = Json.encode(value)`",
  ["cosmic.json Json .loads"] = "`Json.decode(text)` reads JSON text: `local value, why = Json.decode(text)`",
  -- What Lua 5.1 named otherwise, by the library (`lua: <library>`).
  ["lua: table .getn"] = "`#list` is the length of an array",
  ["lua: table .maxn"] = "`#list` is the length of an array; for a map keyed by integers, take the largest key in a loop over `pairs`",
  ["lua: table .foreach"] = "write a loop: `for k, v in pairs(map) do ... end`, or `for i, v in ipairs(list) do ... end` for an array",
  ["lua: table .foreachi"] = "write a loop: `for i, v in ipairs(list) do ... end`",
  ["lua: math .pow"] = "write `x ^ y`",
  ["lua: math .mod"] = "write `a % b`, or `math.fmod(a, b)`, which rounds toward zero",
  ["lua: math .log10"] = "write `math.log(x, 10)`",
  ["lua: math .sinh"] = "write `(math.exp(x) - math.exp(-x)) / 2`",
  ["lua: math .cosh"] = "write `(math.exp(x) + math.exp(-x)) / 2`",
  ["lua: math .tanh"] = "write `1 - 2 / (math.exp(2 * x) + 1)`",
  ["lua: string .gfind"] = "`string.gmatch(text, pattern)` gives the iterator",
  ["cosmic.fs Fs .exists"] = "`Fs.status(path)` tells whether anything is there: `local status = Fs.status(path)!`, " ..
    "then `status.exists`",
  ["cosmic.fs Fs .glob"] = "`Fs.walk(root)` lists every file under `root`, relative to it: filter the list with `path:match(...)`",
  ["cosmic.fs Fs .listdir"] = "`Fs.list(path)` lists the names in a directory",
  ["cosmic.fs Fs .readdir"] = "`Fs.list(path)` lists the names in a directory",
}

-- What [`Web.serve`] took beside its own options before they were under `server`.
for _, name in ipairs({ "listeners", "listening", "listen", "tls", "clear", "limits", "timeout_ns", "idle_ns", "head_ns",
    "body_ns", "compress", "grace_ns", "on_ready", "on_listen", "on_stop" }) do
  Refusals.advice["cosmic.web.types Types.ServeOptions ." .. name] = "it is under `server`: write `{ server = { " .. name ..
    " = ... } }`"
end

--- The library's advice for a field `name` that `decl` lacks, or nil. The key of a library of the language is `lua:`, for
--- whatever module declares it.
function Refusals.advised(decl: Decl, name: string): string?
  local module = if Naming.language(decl.module) then "lua:" else decl.module end
  return Refusals.advice[module .. " " .. (if module == "lua:" then Naming.owner(decl) else decl.name end) .. " ." .. name]
end

--- Whether a value of the optional type `t` may be `false` where it is not nil (a `boolean` or `false`): `false` is then
--- a value of it, which a test for truth takes for nil. A `true?` holds none; a `T?` of a type parameter is held as one that
--- may (`T` may stand for `boolean`).
function Refusals.holds_boolean(ctx: Ctx, t: Type): boolean
  if not nilable(t) then
    return false
  end
  for _, m in ipairs(members_of(ctx.store, ctx.store:non_nil(t))) do
    if (is_bool(m) and m.tag ~= "true") or m.tag == "var" then
      return true
    end
  end
  return false
end
local holds_boolean = Refusals.holds_boolean

--- Whether `lost` stopped the proof of the read `xs[i]`.
local function lost_for(lost: Context.Lost?, xs: Ast.Name, i: Ast.Name): boolean
  local object = if lost ~= nil then peel(lost.object) else nil end
  return lost ~= nil and object ~= nil and (object.kind == "Name") and object.binding ~= nil and
    object.binding == xs.binding and lost.var == i.binding
end

--- The loop around the read `xs[i]` whose index is `i`, of the form of one that counts the keys of `xs`, that its body
--- stopped from counting them, or the range test of `i` against `#xs` around it that its condition or block stopped
--- ([`Context.Lost`]), innermost first; nil for none. The range tests are looked through before the loops: a loop's
--- index is a binding of its own, which no range test around the loop bounds, so a read matches one kind at most.
local function lost_proof(ctx: Ctx, xs: Ast.Name, i: Ast.Name): Context.Lost?
  for k = #ctx.lost_ranges, 1, -1 do
    local lost = ctx.lost_ranges[k]
    if lost_for(lost, xs, i) then
      return lost
    end
  end
  for k = #ctx.loops, 1, -1 do
    local lost = assert(ctx.loops[k]).lost
    if lost_for(lost, xs, i) then
      return lost
    end
  end
  return nil
end

--- Why the code `node`, in the body of a loop over `#xs` with the index `i` or in the condition or block of a range test
--- of `i` against `#xs` (`ranged`), may shorten `xs` ([`Writes.length_breaker`]).
local function lost_reason(node: Ast.Node, xs: string, i: string, ranged: boolean): string
  if (node.kind == "Call") or (node.kind == "MethodCall") then
    return "it calls a function that may run code of the program (one the program declares or the library's that may, " ..
      "or one given a function or a class value), so move the call out of the " .. (if ranged then "`if`" else "loop" end) ..
      " or read the element once with `!`"
  elseif (node.kind == "Binary") then
    return "it compares values whose `__lt` or `__le` may run code of the program"
  elseif (node.kind == "ForIn") then
    return "it loops over an iterator that may run code of the program (`ipairs` and `pairs` of a table do not)"
  elseif (node.kind == "Local") then
    return "the handler of its `<close>` local runs code of the program"
  end
  return "it assigns " .. quoted(xs) .. " or " .. quoted(i) .. ", writes " .. quoted(xs) .. " at another key, or writes a nil"
end

--- The fix for a read `e` of an index that may be nil. A map's key may be missing, so its read is tested, taken with
--- `!` (`e!`, which is `must(e)` and raises at nil alone) or given a default. For an array, the counted loop and the range
--- test are offered only where they could apply: an array that is a local name, read at a name. [`Array.at`] and `!` take
--- any array and key; `or <default>` is steered from.
--
-- A value that may hold a boolean (`t`) is not given a default with `or`, which replaces false.
local function index_fix(ctx: Ctx, e: Ast.Index, t: Type): string
  local xs, key = text_of(ctx, e.object), text_of(ctx, e.key)
  local read = text_of(ctx, e)
  local flag = holds_boolean(ctx, t)
  if ctx.map_reads[e.id] == true then
    if flag then
      return "test it (`local v = " .. read .. " if v ~= nil then ... end`), or take it with `" .. read .. "!` where " ..
        "the key must be there"
    end
    return "test it (`local v = " .. read .. " if v ~= nil then ... end`), take it with `" .. read .. "!` where " ..
      "the key must be there, or write `" .. read .. " or <default>` where a missing key means that default"
  end
  local object, at = peel(e.object), peel(e.key)
  local parts = "iterate with `for _, v in ipairs(" .. xs .. ")`, "
  local lost = if object.kind == "Name" and at.kind == "Name" then lost_proof(ctx, object, at) else nil end
  if lost ~= nil then
    -- The first line of the code, cut at a character to at most 60.
    local loop = text_of(ctx, lost.node):match("^[^\n]*") or ""
    if utf8.len(loop) ~= nil and (utf8.len(loop) or 0) > 60 then
      loop = loop:sub(1, (utf8.offset(loop, 58) or 58) - 1) .. "..."
    elseif #loop > 60 then
      loop = loop:sub(1, 57) .. "..."
    end
    local proof = if lost.ranged == true then "the range test of " .. quoted(key) .. " against `#" .. xs .. "`" else
      "the loop over `#" .. xs .. "`" end
    local where = if lost.ranged == true then "its condition or its block" else "its body" end
    return parts .. "or read it with `" .. read .. "!` (raises where it is missing): " .. proof .. " reads " ..
      quoted(read) .. " as a value only while nothing in " .. where .. " may shorten " .. quoted(xs) .. ", and " ..
      quoted(loop) .. " (line " .. tostring(Lexer.y(ctx.tokens, lost.node.first)) .. ") may: " .. lost_reason(lost.node, xs, key, lost.ranged == true)
  end
  if object.kind == "Name" and at.kind == "Name" then
    parts = parts .. "count the keys with `for " .. key .. " = 1, #" .. xs .. " do` or test the index with `if " .. key ..
      " >= 1 and " .. key .. " <= #" .. xs .. " then`, which read " .. quoted(read) .. " as a value only where nothing " ..
      "in the body, before the read or after it, calls a function that may run code of the program: one it declares, " ..
      "one of the library that may (`table.remove`, `pcall`), or one given a function or a class value " ..
      "(`print`, `tostring`, `string.*`, `math.*`, `table.insert`, `ipairs`, `pairs` and a string's methods, given " ..
      "strings, numbers or tables of them, do not count, nor does a call not given " .. quoted(xs) .. " where it is a local " ..
      "made with a table literal that nothing else has been given), compares values of a class with `<`, `<=`, `>` or `>=`, " ..
      "loops with `for ... in` over other than `ipairs` or `pairs`, or assigns " .. quoted(xs) .. " or " .. quoted(key) ..
      "; else "
  end
  return parts .. "read it with `Array.at(" .. xs .. ", " .. key .. ")` (`cosmic.array`: raises when missing)" ..
    " or `" .. read .. "!`, or test it (`local v = " .. read .. " if v ~= nil then ... end`); `or <default>` turns an out-of-range " ..
    "read into a wrong value"
end

--- Whether `e` is a name, or a field of one.
local function rooted(e: Ast.Exp): boolean
  local at = peel(e)
  return at.kind == "Name" or (at.kind == "Field" and rooted(at.object))
end

--- The fix for the call `e` of `table.unpack` whose range may reach past the array ([`Calls.unpacked`]): the call with
--- the range held inside where its text shows one, and the form of such a call where it does not. Nil for any other call.
function Refusals.range_fix(ctx: Ctx, e: Ast.Node): string?
  local call = peel(e)
  local range = ctx.ranged[call.id]
  if range == nil or call.kind ~= "Call" then
    return nil
  end
  local xs, from, to = call.args[1], call.args[2], call.args[3]
  local held = "`table.unpack(xs, math.max(i, 1), math.min(j, #xs))`, with the array in a local `xs` and each key in a local of its own"
  if xs ~= nil and from ~= nil and range.plain and rooted(xs) and not (range.starts and range.ends) then
    local list = text_of(ctx, xs)
    held = "`table.unpack(" .. list .. ", " .. (if range.starts then text_of(ctx, from) else "math.max(" .. text_of(ctx, from) .. ", 1)" end) ..
      (if to == nil then "" elseif range.ends then ", " .. text_of(ctx, to) else ", math.min(" .. text_of(ctx, to) .. ", #" .. list .. ")" end) .. ")`"
  end
  return "a key outside the array reads nil, so hold the range inside it: " .. held ..
    "; for one value, test it or take it with `!` after the call, and for a fixed number of them, take each into a local and test it"
end

--- The fix for a value of type `t` that may be nil: test it, or take it with `!`, which raises at nil alone (a `false`
--- passes).
function Refusals.nil_fix(ctx: Ctx, node: Ast.Node, t: Type): string
  local e = peel(node)
  if (e.kind == "Nil") then
    return "`nil` is always nil, so no test helps: write the value meant in its place"
  end
  local ranged = Refusals.range_fix(ctx, e)
  if ranged ~= nil then
    return ranged
  end
  if (e.kind == "Call") or (e.kind == "MethodCall") then
    local call = subject(ctx, e)
    return "take the value with `local v = " .. text_of(ctx, e) .. "!`, or test it first (`if v == nil then " ..
      Naming.on_nil(ctx, "v") .. " end`); " .. call .. " answers nil when it fails"
  end
  if e.kind == "Index" then
    return index_fix(ctx, e, t)
  end
  local s = text_of(ctx, e)
  if (e.kind == "Field") then
    return "copy " .. quoted(s) .. " to a local and test that: `local v = " .. s .. " if v ~= nil then ... end`, or " ..
      "take it with `" .. s .. "!`"
  end
  return "test it first (`if " .. s .. " == nil then " .. Naming.on_nil(ctx, s) .. " end`), or " ..
    "take it with `" .. s .. "!`"
end
local nil_fix = Refusals.nil_fix

--- Whether the type `t` names `invalid` anywhere.
function Refusals.names_invalid(t: Type): boolean
  if t.tag == "invalid" then
    return true
  end
  for _, part in ipairs(Types.parts(t)) do
    if Refusals.names_invalid(part) then
      return true
    end
  end
  return false
end
local names_invalid = Refusals.names_invalid

--- For `e` that names a local made by a `local` statement with a type that has no nil (a cursor made of a value, which
--- runs out to nil later: `local p = 1`): the fix that declares it optional where it is made, so it may be nil. Nil for
--- a parameter, a loop variable, a global, or a local whose type has nil or reads otherwise with `?`.
function Refusals.optional_local(ctx: Ctx, e: Ast.Node): string?
  local at = peel(e)
  if not (at.kind == "Name") then return nil end
  local id = at.binding
  if id == nil then return nil end
  local v, t = ctx.scoped.vars[id], ctx.vars[id]
  if v == nil or t == nil or v.kind ~= "local" then return nil end
  -- A type that `T?` writes plainly: no union, function or type variable, whose `?` would read otherwise.
  local tag = t.tag
  if not (tag == "integer" or tag == "number" or tag == "string" or tag == "boolean" or tag == "true" or
      tag == "false" or tag == "named" or tag == "array" or tag == "map") then
    return nil
  end
  local shown = Types.display(t, ctx.binders, ctx.fn_names)
  return "declare `" .. at.text .. "` `" .. shown .. "?` where it is declared (`local " .. at.text .. ": " .. shown ..
    "? = ...`), so it may be nil"
end

--- The one field of the record `got` whose value is what `want` asks for, and its type: `JOB.spec` is a [`Shape.Spec`]
--- where `JOB` is a [`Shape.Typed`]. Nil where there is none, or several.
local function held_field(ctx: Ctx, got: Type, want: Type): Types.Field?, Type
  local body = if got.tag == "named" and want.tag == "named" and not got.value then got.decl.body else nil end
  if body == nil or not (got.tag == "named" and want.tag == "named") then return nil, want end
  local found: Types.Field? = nil
  local held: Type = want
  for _, field in ipairs(body.fields) do
    local t = field.type
    if t.tag == "named" and t.decl == want.decl and not t.value and field.name:find("^[%a_][%w_]*$") ~= nil then
      if found ~= nil then return nil, want end
      found, held = field, Lookup.put_in(ctx, got, t)
    end
  end
  return if found ~= nil and below(ctx, held, want) then found else nil end, held
end

--- Reports that the value of `node`, of type `got`, is not below `want`, and `r` says why. `where` is a phrase that
--- says what wants it, with a space before it, or "". `named` is how to write `want` where the program spells it
--- otherwise than the type is (a parameter of a generic function that a failed inference made `invalid`).
function Refusals.refused(ctx: Ctx, node: Ast.Node, got: Type, want: Type, r: Relation.Refusal, where: string, named?: string)
  local s = subject(ctx, node)
  local g, w = show(ctx, got), named or show(ctx, want)
  local shown = { g, w }
  -- Where the two share a name of two declarations (`Request` of two modules), the message writes each with its module
  -- (`gm`, `wm`, `disp`); a fix and `shown` keep the program's own spelling. A quiet walk drops the message unread.
  local qualify = if ctx.quiet == 0 then Types.clashing({ got, want }) else nil end
  local function disp(t: Type): string
    return Types.display(t, ctx.binders, ctx.fn_names, nil, qualify)
  end
  local gm = if qualify ~= nil then disp(got) else g end
  local wm = if qualify ~= nil and named == nil then disp(want) else w end
  local alternatives = r.alternatives
  local only = if alternatives ~= nil and #alternatives == 1 then alternatives[1] else nil end
  if r.code == "union_none" and only ~= nil and (r.sub.tag == "named") and Types.inferred_record(r.sub.decl) then
    -- A record inferred for a literal, where one record or nil is wanted: why that record refuses it is the reason.
    r = only
  end
  local code = r.code
  local from, into = r.sub, r.super
  if code ~= "declaration_value" then
    -- A module held in what is given (the `Box<Queue>` of `Bx.of(Queues)`, the `Queue` of an argument beside a `{Queue}`)
    -- where a value of its declaration is wanted, whatever the place around it (`Queue?`, a generic, an optional field).
    -- The module in `t` where `decl` is nil, else the type of values of `decl`.
    local function find(t: Type, decl: Decl?): Type?
      if (t.tag == "named") then
        if decl == nil and t.value and (t.decl.kind == "record" or t.decl.kind == "class") then
          return t
        elseif decl ~= nil and not t.value and t.decl == decl then
          return t
        end
      end
      for _, part in ipairs(Types.parts(t)) do
        local found = find(part, decl)
        if found ~= nil then
          return found
        end
      end
      return nil
    end
    local held = find(got, nil)
    if held ~= nil and (held.tag == "named") then
      local wanted = find(want, held.decl)
      if wanted ~= nil then
        code, from, into = "declaration_value", held, wanted
      end
    end
  end
  local e = peel(node)
  -- An argument of a library's function, or a field of its record: the program cannot edit what that takes.
  local argument = ctx.argument
  local library = Naming.fixed(ctx, if argument ~= nil then argument.module else ctx.wanted_by end)
  -- What a call of a library's function answers is made there, so the program declares a copy. A global
  -- (`assert`, `select`) may answer what it was given.
  local maker = if e.kind == "Call" or e.kind == "MethodCall" then ctx.given_by[e.id] else nil end
  local answered = maker ~= nil and not (e.kind == "Call" and peel(e.callee).kind == "Name" and maker == Naming.GLOBALS)
  if code == "nil" then
    -- A function given may be called with nil where it takes none: `r` is of the parameter alone.
    local first, second = r.path[1], r.path[2]
    local whole = second == nil or (second.kind == "nil" and #r.path == 2)
    local parameter = if first ~= nil and first.kind == "parameter" and whole then first.index else nil end
    local bound = if e.kind == "Name" then e.binding else nil end
    local own = if bound ~= nil then ctx.scoped.vars[bound] else nil end
    if got.tag == "nil" and library then
      report(ctx, "nil_not_allowed", node, "nil is given" .. where .. ", where " .. quoted(wm) .. " is wanted",
        "give a value of type " .. quoted(w), shown)
    elseif got.tag == "nil" then
      -- A local made of a value and set to nil later (a cursor that runs out) is declared optional where it is made.
      local target = ctx.written
      local cursor = if target ~= nil then Refusals.optional_local(ctx, target) else nil end
      report(ctx, "nil_not_allowed", node, "nil is given" .. where .. ", where " .. quoted(wm) .. " is wanted",
        if cursor ~= nil then cursor .. ", or give a value" else
          "give a value, or declare what takes it `" .. show(ctx, ctx.store:optional(want)) ..
            "` (a parameter or field `name?: T`)" end, shown)
    elseif (e.kind == "Index") then
      report(ctx, "index_may_be_nil", node, s .. " is " .. quoted(gm) .. " (an index read may be nil), where " ..
          quoted(wm) .. " is wanted" .. where,
        index_fix(ctx, e, got), shown)
    elseif got.tag == "fn" and parameter ~= nil then
      report(ctx, "nil_not_allowed", node, s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) .. " is wanted" .. where ..
          ": it may be called with nil as its argument " .. tostring(parameter) .. ", which it takes as " .. quoted(disp(r.super)),
        if e.kind == "FunctionLit" or (own ~= nil and own.kind == "function") then
          "declare that parameter `" .. show(ctx, ctx.store:optional(r.super)) .. "`, and test it for nil in the function"
          else
          "pass a function of your own that tests its argument for nil and calls " .. s
          end, shown)
    elseif got.tag ~= "nil" and not nilable(got) then
      -- Whether a function of the value itself is where the nil arrives, as its argument. What a function takes is compared
      -- the other way round, so a parameter of a parameter is not.
      local taking, reversed = false, false
      for _, step in ipairs(r.path) do
        if step.kind == "parameter" or step.kind == "rest" then
          reversed = not reversed
          taking = reversed
        elseif step.kind ~= "nil" then
          taking = false
        end
      end
      report(ctx, "nil_not_allowed", node, s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) .. " is wanted" .. where ..
          (if taking then ": a function in it takes " .. quoted(disp(r.super)) .. " where it may be called with nil" else
            ": a value in it that may be nil stands where " .. quoted(disp(r.super)) .. " is wanted" end),
        "give a value of type " .. quoted(w) .. (if library then "" else ", or change the declaration to " .. quoted(g) end), shown)
    else
      report(ctx, "nil_not_allowed", node, s .. " is " .. quoted(gm) .. ", so it may be nil, where " .. quoted(wm) ..
          " is wanted" .. where, nil_fix(ctx, node, got), shown)
    end
  elseif code == "view_as_mut" then
    -- A view where a `mut` collection of a parameter that nothing else solved is wanted taints it: the collection
    -- wanted is the view, made `mut`.
    local super = disp(r.super)
    local made = w
    if names_invalid(r.super) and g:sub(1, 1) == "{" then
      made = "mut " .. g
      super = "mut " .. gm
    end
    local held = Types.display(r.sub, ctx.binders, ctx.fn_names)
    local fix = if answered then "copy what it holds into a collection of your own, declared `" .. made .. "`" else
      Naming.declare_mut(ctx, node, made) .. ", or pass a collection made `mut`" end
    -- An argument's receiver is a parameter, which may be `mut` by mistake: one typed as the view takes both.
    local callee = where:match("^ as argument %d+ of (`.+`)$")
    if callee ~= nil and not library then
      fix = fix .. "; or, if " .. callee .. " does not change it, declare that parameter `" .. held .. "`, which takes both"
    end
    report(ctx, "view_as_mut", node, s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) .. " is wanted" .. where ..
        ": the view " .. quoted(disp(r.sub)) .. " is not " .. quoted(super) .. ", which the receiver may change", fix, shown)
  elseif code == "invariant_mut" or code == "invariant_key" then
    report(ctx, "invariant_mut", node, quoted(disp(r.sub)) .. " is not " ..
        quoted(disp(r.super)) .. " (" .. s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) ..
        " is wanted" .. where .. "): a receiver could store another element type through a `mut` collection",
      if answered and library then "copy what it holds into a collection of your own, declared " .. quoted(w) elseif library then "declare " .. s .. " " .. quoted(w) .. " where it is made" else
        "pass a view, or declare the receiver's type " .. quoted(g) .. " as the argument has it" end, shown)
  elseif code == "declaration_value" then
    local decl: Decl? = nil
    if from.tag == "named" then
      decl = from.decl
    elseif into.tag == "named" then
      decl = into.decl
    end
    local name, kind = g, "record"
    local namem = gm
    if decl ~= nil then
      name, kind = decl.name, decl.kind
      namem = Types.spelled(decl, qualify)
    end
    if kind == "integer_enum" and (from.tag == "named") and from.value then
      report(ctx, "declaration_value", node, s .. " is " .. quoted(gm) .. ", the table of the members of the integer enum " ..
          quoted(namem) .. ", where " .. quoted(wm) .. " is wanted" .. where,
        "pass a member (" .. quoted(name .. ".NAME") .. "), not the table", shown)
    elseif kind ~= "class" then
      -- A module is a record used as a value, and the places that hold one (a field `Seatbelt: Seatbelt`, an array
      -- `{Child}`, `local raw: hash = require(...)`) are typed with the record, whose values are not the module.
      local fix = "call a function on the module (" .. quoted(name .. ".f(...)") .. ") or pass the function itself, not the module"
      local required = if decl ~= nil then Naming.require_fix(ctx, decl) else nil end
      if required ~= nil then
        fix = required .. ", instead of passing it" .. where
      end
      report(ctx, "declaration_value", node, s .. " is " .. quoted(gm) .. ", the table of the functions of " .. quoted(namem) ..
          ", where " .. quoted(wm) .. " is wanted" .. where, fix, shown)
    elseif (from.tag == "named") and from.value then
      local fix = "make a value with a table literal typed as the type (`local v: " .. name .. " = { ... }`), or call a " ..
        "function of " .. quoted(name) .. " that makes one (`" .. name .. ".new(...)`)"
      local required = if decl ~= nil then Naming.require_fix(ctx, decl) else nil end
      if required ~= nil then
        -- A class of another module, stored where its values belong: the module is required where it is used.
        fix = required .. ", instead of passing it" .. where .. "; to make a value, call a function of " .. quoted(name) ..
          " that makes one (`" .. name .. ".new(...)`)"
      end
      report(ctx, "declaration_value", node, s .. " is " .. quoted(gm) .. ", the table of the functions of " .. quoted(namem) ..
          ", where a value of " .. quoted(wm) .. " is wanted" .. where, fix, shown)
    else
      report(ctx, "declaration_value", node, s .. " is a value of " .. quoted(namem) .. ", where the declaration " ..
          quoted(namem) .. " itself is wanted" .. where,
        "pass the declaration " .. quoted(name) .. ", not a value of it", shown)
    end
  elseif code == "record_as_map" or code == "map_as_record" then
    report(ctx, "record_as_map", node, s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) .. " is wanted" .. where ..
        ": " .. (if code == "record_as_map" then "a record is not a map" else "a map is not a record" end),
      "pass a value of the declared type, or declare a map `{K: V}` for the data that is keyed", shown)
  elseif code == "any_source" or code == "any_sink" then
    if code == "any_source" then
      report(ctx, "any_use", node, s .. " is untrusted data (`any`), where " .. quoted(wm) .. " is wanted" .. where,
        "validate it with a [`cosmic.shape`] validator, or test its tag (`type(" .. text_of(ctx, e) ..
          ") == \"string\"`), and use the checked value", shown)
    else
      report(ctx, "any_use", node, s .. " is " .. quoted(gm) .. " and would be stored as untrusted data (`any`)" .. where,
        "declare what holds it with the type it has: `any` takes a value only as an argument to a parameter declared `any`",
        shown)
    end
  else
    local leaf = ""
    if code == "invariant_generic" then
      -- The arguments may well be related (`integer` is below `number`): the uses differ because the declaration both
      -- reads and writes that argument.
      leaf = " (" .. quoted(disp(r.sub)) .. " and " .. quoted(disp(r.super)) ..
        " are two types, and a type argument the declaration both reads and writes (by a `mut` field, a `mut` " ..
        "collection or a map's key) must be the same: " .. quoted(gm) .. " is no " .. quoted(wm) .. ")"
    elseif code == "loop_fills" then
      local second = if r.sub.tag == "fn" then r.sub.params[2] else nil end
      leaf = " (a `for` over " .. quoted(disp(r.super)) .. " passes each value back as a second argument, and " .. quoted(disp(r.sub)) ..
        " takes " .. (if second ~= nil then quoted(disp(second.type)) else "another type" end) .. " there)"
    elseif (r.sub ~= got or r.super ~= want) and not (code == "not_listed" and (r.sub.tag == "named") and
        Types.inferred_record(r.sub.decl)) then
      leaf = " (" .. quoted(disp(r.sub)) .. " is not below " .. quoted(disp(r.super)) .. ")"
    end
    local change = if library then "" else ", or change the declaration to " .. quoted(g) end
    local fix = "pass a value of type " .. quoted(w) .. change
    if code == "nominal" and (e.kind == "Name" or e.kind == "Field") then
      local inner, held = held_field(ctx, got, want)
      if inner ~= nil then
        fix = "pass `" .. text_of(ctx, e) .. "." .. inner.name .. "`, of type " ..
          quoted(Types.display(held, ctx.binders, ctx.fn_names)) .. change
      end
    end
    local inferred = if (r.sub.tag == "named") and not r.sub.value then Types.inferred_record(r.sub.decl) else false end
    if inferred and code == "nominal" then
      -- A record inferred for a literal is below a record of the same fields, and no class: a class's values are made
      -- by a literal written against it.
      local sup = r.super
      local extra: string? = nil
      local mine = if (r.sub.tag == "named") then r.sub.decl.body else nil end
      local theirs = if (sup.tag == "named") and sup.decl.kind == "record" then sup.decl.body else nil end
      if mine ~= nil and theirs ~= nil then
        local declared: mut {string: boolean} = {}
        for _, f in ipairs(theirs.fields) do
          declared[f.name] = true
        end
        for _, f in ipairs(mine.fields) do
          if extra == nil and declared[f.name] ~= true then
            extra = f.name
          end
        end
      end
      fix = (if extra ~= nil then "remove `" .. extra .. "`, which " .. quoted(Types.display(sup, ctx.binders, ctx.fn_names)) ..
          " has no field of, or " else "" end) .. "write the literal against " .. quoted(w) .. " where it is made (`local v: " ..
        w .. " = { ... }`)"
    end
    local held = where:match("^ in the assignment to `([%a_][%w_]*)`$")
    local text_wanted = want == ctx.store.string
    if not text_wanted and (want.tag == "union") then
      -- `string?` wants a text as well.
      text_wanted = true
      for _, m in ipairs(members_of(ctx.store, want)) do
        if m ~= ctx.store.string and m.tag ~= "nil" then
          text_wanted = false
        end
      end
    end
    if text_wanted and Types.declares_method(got, "__tostring") then
      -- A class value with a text of its own (a [`cosmic.failure`]) is no string, and `tostring` gives its text.
      fix = "pass its text, `tostring(" .. text_of(ctx, node) .. ")`" .. change
    end
    if text_wanted and (got.tag == "array") and below(ctx, got.element, ctx.store.string) then
      -- A list of texts is no text: `table.concat` joins its lines into one.
      fix = "join the list to one text, `table.concat(" .. text_of(ctx, node) .. ", \"\\n\")` (and `.. \"\\n\"` for " ..
        "a final newline)" .. change
    end
    if argument ~= nil and argument.callee == "next" and argument.module == Naming.GLOBALS and got.tag == "array" and want.tag == "map" then
      fix = "`next` reads a map: test an array with `#" .. text_of(ctx, node) .. " == 0`, and walk it with `ipairs`"
    elseif argument ~= nil and argument.callee == "pairs" and argument.module == Naming.GLOBALS and got.tag == "array" and want.tag == "map" then
      fix = "`pairs` walks a map: walk an array with `for i, v in ipairs(" .. text_of(ctx, node) .. ") do`"
    end
    if want.tag == "nil" and held ~= nil then
      -- A local given `nil` and no type holds nil alone (`local x = nil`).
      fix = "declare `" .. held .. "` optional where it is made: `local " .. held .. ": " .. g ..
        (if nilable(got) then "" else "?" end) .. " = nil`"
    end
    local body = Types.unfold(want)
    if body ~= want then
      -- A recursive alias is wanted: its arms are what the program has to choose among.
      local arms: mut {string} = {}
      for _, m in ipairs(members_of(ctx.store, body)) do
        if m.tag ~= "nil" then
          arms[#arms + 1] = quoted(show(ctx, m))
        end
      end
      table.sort(arms)
      leaf = leaf .. "; " .. quoted(w) .. " is " .. listed(arms)
      fix = "make the value one of the arms of " .. quoted(w) .. ": " .. listed(arms) .. ", which " .. quoted(g) .. " is none of"
      if (want.tag == "named") then
        local advised = Refusals.advice[want.decl.module .. " " .. want.decl.name]
        if advised ~= nil then
          fix = fix .. "; " .. advised
        end
      end
    end
    if code == "number_for_integer" then
      fix = "convert with `math.tointeger(" .. text_of(ctx, e) .. ")` or `math.floor(" .. text_of(ctx, e) ..
        ")`" .. (if library then "" else ", or declare what takes it `number`" end)
      local target = ctx.written
      local bound = if target ~= nil then target.binding else nil end
      local start = if bound ~= nil then ctx.starts[bound] else nil end
      if start ~= nil and target ~= nil then
        -- `math.tointeger` of a fraction is nil, and the name is an integer only because it started as one.
        local float = if start:find("^-?%d+$") then start .. ".0" else nil end
        fix = "start " .. subject(ctx, target) .. " as " .. (if float ~= nil then "`" .. float .. "`" else "a float" end) ..
          " where it is declared, or declare what takes it `number` (`local " .. target.text .. ": number = " .. start .. "`)"
      end
    elseif code == "not_listed" then
      local sub = quoted(Types.display(r.sub, ctx.binders, ctx.fn_names))
      local field = r.field
      if field ~= nil then
        -- A type conforms to an interface by having each of its fields as the interface declares them.
        local written = (if field.mut == true then "mut " else "" end) .. field.name ..
          (if field.omittable == true then "?" else "" end) .. ": " ..
          Types.display(if field.omittable == true then ctx.store:non_nil(field.type) else field.type end, ctx.binders,
            ctx.fn_names)
        leaf = leaf .. " (" .. quoted(disp(r.sub)) .. (if r.has_name == true then " has `" .. field.name .. "`, but not as " else
          " has no field " end) .. quoted(written) .. ", which " .. quoted(disp(r.super)) .. " declares)"
        fix = "declare `" .. written .. "` in " .. sub .. ", as the interface does, or pass a value that has it"
        if (r.sub.tag == "named") and Naming.fixed(ctx, r.sub.decl.module) then
          fix = "pass a value of your own that has it: a program adds no field to what a library declares"
        end
        if (r.sub.tag == "named") and Types.shape_record(r.sub.decl) then
          fix = "write `" .. written .. "` in the braces of " .. sub .. ", or pass a value that has it"
        end
        if (r.sub.tag == "named") and Types.inferred_record(r.sub.decl) then
          local record = Types.display(r.super, ctx.binders, ctx.fn_names)
          local name = text_of(ctx, e)
          local against = "write the literal against " .. quoted(record) .. " where it is made (`local " ..
            (if name:match("^[%a_][%w_]*$") then name else "v" end) .. ": " .. record .. " = { ... }`)"
          fix = "give `" .. field.name .. "` in the literal as " .. quoted(Types.display(r.super, ctx.binders, ctx.fn_names)) ..
            " declares it, or " .. against
          if field.mut == true then
            -- A write through the record wanted would change, or add, a field that the literal's own record holds fixed.
            fix = against .. ": a write of `" .. field.name .. "` through " .. quoted(record) ..
              " would change a record whose type does not let it"
            if r.has_name == true and field.omittable ~= true and name:match("^[%a_][%w_]*$") ~= nil then
              -- Its own writes make the literal's field `mut`, of the type of its value.
              fix = fix .. "; or give `" .. field.name .. "` a value of exactly " .. quoted(Types.display(
                ctx.store:non_nil(field.type), ctx.binders, ctx.fn_names)) .. " and assign it through `" .. name ..
                "`, which makes it `mut`"
            end
          end
        end
      else
        fix = "pass a record, class or interface that has the interface's fields, or one that lists it with `is`"
      end
    elseif code == "mut_as_fixed" and r.field ~= nil then
      local wanted_record = r.super
      local record = Types.display(wanted_record, ctx.binders, ctx.fn_names)
      -- The solver of a generic call may have left an argument open, so no example names the type.
      local generic = (wanted_record.tag == "named") and #wanted_record.args > 0
      if (wanted_record.tag == "named") and generic then
        record = wanted_record.decl.name
      end
      local name = text_of(ctx, e)
      leaf = leaf .. " (the program assigns `" .. r.field.name .. "` of " .. quoted(disp(r.sub)) .. ", and " ..
        quoted(record) .. " declares it fixed, so what a test of it shows would hold after it changes)"
      local example = if generic then "" else " (`local " .. (if name:match("^[%a_][%w_]*$") ~= nil then name else "v" end) ..
          ": " .. record .. " = { ... }`)" end
      local own = (wanted_record.tag == "named") and not Naming.fixed(ctx, wanted_record.decl.module)
      fix = "pass a record made with the value the field has now (`{ " .. r.field.name .. " = ... }`)" ..
        (if own then ", or declare `mut " .. r.field.name .. "` in " .. quoted(record) .. " and write the literal against it" ..
            example else ", or work the value out in a local and write the literal after it" end)
    elseif code == "loop_fills" then
      fix = "pass a function whose second parameter takes what it answers, or that has none"
      if r.super == ctx.store:non_nil(want) and e.kind == "FunctionLit" then
        fix = "leave out its second parameter"
      elseif r.super == ctx.store:non_nil(want) and (e.kind == "Name" or e.kind == "Field") then
        -- The wrapper takes what the type wanted shows, and answers what it does.
        local taken = if r.super.tag == "fn" then r.super.params[1] else nil end
        local answers = disp(r.super):match("^function%b()(.*)$") or ""
        local called = text_of(ctx, e)
        local name = if called:find("^a%f[^%w_]") ~= nil then "b" else "a" end
        local given = if taken == nil then "" elseif taken.omittable == true then name .. "?: " .. disp(ctx.store:non_nil(taken.type)) else
          name .. ": " .. disp(taken.type) end
        fix = "pass a function of your own that calls it (`function(" .. given .. ")" .. answers .. " return " .. called .. "(" ..
          (if taken ~= nil then name else "" end) .. ") end`)"
      end
    elseif code == "may_return" then
      fix = "declare the function `: never` and end it with `error`, or pass a function that returns"
    end
    report(ctx, "not_assignable", node, s .. " is " .. quoted(gm) .. ", where " .. quoted(wm) .. " is wanted" .. where ..
        leaf, fix, shown)
  end
end
local refused = Refusals.refused

--- Whether the checker sees the parameter list of the function `node` writes or names: a function literal, or a
--- `local function` that nothing assigns. The type of a variable, field, parameter or return of function type is what
--- was declared, which may leave out parameters the value takes ([`Relation.subtype_known`]).
function Refusals.knows_parameters(ctx: Ctx, node: Ast.Node): boolean
  if ctx.no_drop then
    return false
  end
  local at = peel(node)
  if at.kind == "FunctionLit" then
    return true
  end
  if at.kind == "Name" then
    local id = at.binding
    if id == nil then
      return false
    end
    local v = ctx.scoped.vars[id]
    return v ~= nil and v.fn ~= nil and not v.assigned
  end
  return false
end
local knows_parameters = Refusals.knows_parameters

--- Whether the value of `node`, of type `got`, may stand where `want` is wanted, reporting it where not.
function Refusals.expect(ctx: Ctx, node: Ast.Node, got: Type, want: Type, where: string, named?: string): boolean
  local known = knows_parameters(ctx, node)
  if below(ctx, got, want) or (known and Relation.subtype_known(ctx.judge, got, want)) then
    return true
  end
  local r = ctx.judge:refuse(got, want)
  if r ~= nil then
    refused(ctx, node, got, want, r, where, named)
  end
  return false
end
local expect = Refusals.expect

--- [`expect`] for a position that accepts any value as `any`: an argument to a parameter declared `any`.
function Refusals.expect_argument(ctx: Ctx, node: Ast.Node, got: Type, want: Type, where: string, named?: string): boolean
  if want.tag == "any" then
    return true
  end
  return expect(ctx, node, got, want, where, named)
end

--- Reports a form a later piece of the checker types, whose result is `invalid`.
function Refusals.unchecked(ctx: Ctx, code: Code, node: Ast.Node, what: string)
  local row = Codes.row(code)
  report(ctx, code, node, what .. ", which the checker types in a later piece: its result is `invalid`, and reported " ..
      "here so that no `invalid` is silent", row ~= nil and row.fix or "none yet") -- checked: and_ternary
end

return Refusals
