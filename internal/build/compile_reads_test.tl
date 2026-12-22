--- What moves the digest a compile is keyed by ([`internal.build.compile_reads`]): an edit to a part of a module that the
--- module compiled names, or that such a part names in turn, and no other.
local CompileReads = require("internal.build.compile_reads")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local ShapeKey = require("internal.build.shape_key")

--- What gives the digest of each module of a tree of `texts`, by module; one named in `whole` is read whole, as a
--- declaration is.
local function digests(texts: {string: string}, whole?: string): function(slot: string, name: string): string?, string
  return CompileReads.over(function(_: string, module: string): CompileReads.Source?, string
    local text = texts[module]
    if text == nil then return nil, "" end
    local requires: mut {string} = {}
    for _, r in ipairs(Parser.parse(Lexer.lex(text, module), module, "tl").chunk.requires) do
      requires[#requires + 1] = r.module
    end
    return { line = module .. "\n" .. text, requires = requires,
      reads = if module == whole then "" else ShapeKey.reads_of(text, module) end }, ""
  end)
end

--- The digest of the module `name` alone ([`digests`]).
local function digest(texts: {string: string}, name: string, whole?: string): string
  return (assert(digests(texts, whole)(name, name)))
end

--- A library of parts that name one another, and none that another does not.
local lib = [[
local Deep = require("deep")
local record Point
  x: integer
end
local record Lib
  mut near: function(p: Point): integer
  far: string
  record Inner
    held: Lib
  end
  __len: integer
end
local limit = 10
function Lib.make(): Point
  return { x = limit }
end
function Lib.depth(): Deep.Level
  return Deep.level()
end
function Lib.other(): boolean
  return true
end
return Lib
]]

local deep = [[
local record Deep
  type Level = integer
end
function Deep.level(): Deep.Level return 1 end
function Deep.unread(): string return "" end
return Deep
]]

--- Whether an edit of `module` (`from` to `to`, plain text) moves the digest of a module whose source is `user`.
local function moves(user: string, module: string, from: string, to: string, whole?: string): boolean
  local texts: mut {string: string} = { lib = lib, deep = deep, user = user }
  local before = digest(texts, "user", whole)
  local text = assert(texts[module])
  local at, last = text:find(from, 1, true)
  assert(at ~= nil and last ~= nil, from .. " is not in " .. module)
  texts[module] = text:sub(1, at - 1) .. to .. text:sub(last + 1)
  assert(#Parser.parse(Lexer.lex(texts[module]!, module), module, "tl").errors == 0, "the edit does not parse: " .. to)
  return digest(texts, "user", whole) ~= before
end

local uses_make = "local Lib = require(\"lib\")\nlocal function f(): integer return Lib.make().x end\nreturn f\n"

local function test_a_member_read_by_name_is_held_and_no_other()
  assert(moves(uses_make, "lib", "make(): Point", "make(n?: integer): Point"), "the member it calls")
  assert(moves(uses_make, "lib", "x: integer", "x: number"), "the type the member's names")
  assert(moves(uses_make, "lib", "Lib.make", "Lib.made"), "the member it calls, gone")
  assert(not moves(uses_make, "lib", "other(): boolean", "other(): boolean?"), "a member it does not name")
  assert(not moves(uses_make, "lib", "far: string", "far: integer"), "a field it does not name")
  assert(not moves(uses_make, "lib", "return Lib\n", "function Lib.more() end\nreturn Lib\n"), "a member added")
  assert(not moves(uses_make, "lib", "return { x = limit }", "return { x = 2 }"), "a body")
  assert(not moves(uses_make, "deep", "Level = integer", "Level = string"), "a module only another member names")
end

local function test_its_own_text_is_held_whole()
  assert(moves(uses_make, "user", "return Lib.make().x", "return Lib.make().x + 1"), "its own body")
  assert(moves(uses_make, "user", "return f\n", "-- a comment\nreturn f\n"), "its own comment")
end

local function test_a_part_leads_to_the_parts_of_other_modules()
  local user = "local Lib = require(\"lib\")\nreturn { d = Lib.depth() }\n"
  assert(moves(user, "deep", "Level = integer", "Level = string"), "the type of another module its member names")
  assert(not moves(user, "deep", "unread(): string", "unread(): integer"), "a member of it none names")
end

local function test_the_record_used_as_a_type_or_a_value_is_read_whole()
  for _, use in ipairs({ "local x: Lib? = nil\nreturn x", "return Lib", "local L = Lib\nreturn L.make", "return Lib[\"make\"]",
      "return #Lib", "local i: Lib.Inner? = nil\nreturn i" }) do
    local user = "local Lib = require(\"lib\")\n" .. use .. "\n"
    assert(moves(user, "lib", "far: string", "far: integer"), "a field, by: " .. use)
    assert(moves(user, "lib", "return Lib\n", "function Lib.more() end\nreturn Lib\n"), "a member added, by: " .. use)
    assert(moves(user, "deep", "Level = integer", "Level = string"), "what a member leads to, by: " .. use)
  end
end

local function test_a_require_that_binds_no_name_reads_the_whole_module()
  for _, use in ipairs({ "return require(\"lib\").make", "local x: integer = require(\"lib\").make().x\nreturn x",
      "local function f() return require(\"lib\") end\nreturn f" }) do
    assert(moves(use .. "\n", "lib", "far: string", "far: integer"), "by: " .. use)
  end
end

local function test_a_name_bound_in_a_body_is_followed()
  local user = "local function f(): integer\n  local Lib = require(\"lib\")\n  return Lib.make().x\nend\nreturn f\n"
  assert(moves(user, "lib", "make(): Point", "make(n?: integer): Point"))
  assert(not moves(user, "lib", "far: string", "far: integer"))
end

local function test_what_no_name_reads_is_read_with_any_member()
  assert(moves(uses_make, "lib", "__len: integer", "__len: string"), "a metamethod")
  assert(moves(uses_make, "lib", "local record Lib\n", "local record Lib is Deep\n"), "what the record lists")
end

local function test_a_member_the_module_lacks_reads_it_whole()
  local user = "local Lib = require(\"lib\")\nreturn Lib.absent\n"
  assert(moves(user, "lib", "return Lib\n", "function Lib.absent() end\nreturn Lib\n"), "the member added")
  assert(moves(user, "lib", "record Lib\n", "record Lib is Deep\n"), "a member it may now come by")
  assert(moves(user, "lib", "far: string", "far: integer"), "any other")
end

local function test_a_field_a_statement_gives_is_a_part_too()
  local user = "local Lib = require(\"lib\")\nreturn Lib.near\n"
  assert(moves(user, "lib", "return Lib\n", "Lib.near = function(p: Point): integer return p.x end\nreturn Lib\n"))
  assert(not moves(uses_make, "lib", "return Lib\n", "Lib.near = function(p: Point): integer return p.x end\nreturn Lib\n"))
end

local function test_a_module_that_returns_no_record_of_its_own_is_read_whole()
  local user = "local Lib = require(\"lib\")\nreturn Lib.make\n"
  local with = "return Lib\n"
  for _, last in ipairs({ "return { make = Lib.make }\n", "local made = Lib\nreturn made\n" }) do
    local texts: mut {string: string} = { lib = lib:sub(1, -#with - 1) .. last, deep = deep, user = user }
    local before = digest(texts, "user")
    texts["lib"] = (texts["lib"]!:gsub("far: string", "far: integer"))
    assert(digest(texts, "user") ~= before, last)
  end
end

local function test_a_source_read_whole_holds_the_whole_of_what_it_requires()
  -- A declaration file, say: its own text, and every module it requires.
  assert(moves(uses_make, "lib", "far: string", "far: integer", "lib"))
  assert(moves(uses_make, "deep", "unread(): string", "unread(): integer", "lib"))
end

local function test_a_module_that_is_not_there_is_held_as_that()
  local user = "local Gone = require(\"gone\")\nreturn Gone.f\n"
  local texts: mut {string: string} = { user = user }
  local before = digest(texts, "user")
  texts["gone"] = "local record Gone\nend\nfunction Gone.f() end\nreturn Gone\n"
  assert(digest(texts, "user") ~= before)
end

local function test_a_spec_completed_from_the_types_reads_whole_modules()
  local function user(text: string): string
    return "local Lib = require(\"lib\")\nlocal made = Lib.make()\nreturn " .. text .. "\n"
  end
  assert(moves(user("Shape.record_of(made)"), "lib", "far: string", "far: integer"), "a spec completed from the types")
  assert(not moves(user("made"), "lib", "far: string", "far: integer"))
end

--- Whether the digest of `user` moves where the module `name` of `texts` is `text` instead.
local function changes(texts: {string: string}, name: string, text: string): boolean
  local edited: mut {string: string} = {}
  for module, one in pairs(texts) do
    edited[module] = one
  end
  edited[name] = text
  assert(edited[name] ~= texts[name], "the edit changed nothing")
  return digest(edited, "user") ~= digest(texts, "user")
end

--- A function that takes a template is called with a literal, and the build writes a call of the `fill` of the module its
--- parameter's type is of: the source names neither, with slots in the literal or none.
local function test_what_reaches_the_type_of_a_template_reads_the_module_that_fills_it()
  local markup = "local record Markup\n  type Source = string\nend\nfunction Markup.fill(n: integer): string return \"\" end\nreturn Markup\n"
  local page = "local Markup = require(\"cosmic.template.html\")\nlocal record Page\nend\n" ..
    "function Page.show(page: Markup.Source, n?: integer) end\nfunction Page.none() end\nreturn Page\n"
  local texts: mut {string: string} = { ["cosmic.template.html"] = markup, page = page,
    user = "local Page = require(\"page\")\nPage.show(\"<p>x</p>\")\nreturn 1\n" }
  local filled = (markup:gsub("n: integer", "n: string"))
  assert(changes(texts, "cosmic.template.html", filled))
  -- Bound as a type alone, the module's name makes no function of `page` one that takes a template.
  local typed = (page:gsub("local Markup", "local type Markup"))
  assert(changes(texts, "page", typed), "a value made a type")
  texts["page"] = typed
  assert(changes(texts, "page", page), "a type made a value")
  texts["page"] = page
  texts["user"] = "local Page = require(\"page\")\nPage.none()\nreturn 1\n"
  assert(not changes(texts, "cosmic.template.html", filled), "a function that takes no template")
end

local function test_what_takes_a_template_reads_the_escapers_its_code_calls()
  local slots = "local record Slots\n  text: function(v: string): string\nend\nreturn Slots\n"
  local texts: {string: string} = {
    ["cosmic.template.slots"] = slots,
    ["cosmic.template.html"] = "local record Markup\nend\n" ..
      "function Markup.html(src: string): string return src end\nfunction Markup.fill(n: integer): string return \"\" end\nreturn Markup\n",
    user = "local Markup = require(\"cosmic.template.html\")\nreturn Markup.html(\"<p>x</p>\")\n",
  }
  assert(changes(texts, "cosmic.template.slots", (slots:gsub("v: string", "v: integer"))))
end

local function test_what_takes_a_template_reads_only_the_types_its_code_names_of_the_safe_values()
  local safe = "local record Html\n  type SafeHtml = string\n  type SafeAttr = string\n  type SafeUrl = string\n  type SafeUrlPart = string\n" ..
    "  type SafeJson = string\n  type SafeSelector = string\n  type SafeTrigger = string\n  type SafeResourceUrl = string\nend\n" ..
    "function Html.filled(v: string): boolean return v ~= \"\" end\nfunction Html.join(v: string): string return v end\nreturn Html\n"
  local joined, filled = safe:gsub("join%(v: string", "join(v: integer"), safe:gsub("filled%(v: string%)", "filled(v: any)")
  for _, module in ipairs({ "cosmic.template", "cosmic.template.html" }) do
    local texts: {string: string} = {
      ["cosmic.html"] = safe,
      [module] = "local record Markup\nend\nfunction Markup.fill(n: integer): string return \"\" end\n" ..
        "function Markup.html(src: string): string return src end\nreturn Markup\n",
      user = "local Markup = require(\"" .. module .. "\")\nreturn Markup.html(\"<p>x</p>\")\n",
    }
    assert(not changes(texts, "cosmic.html", joined), module)
    assert(changes(texts, "cosmic.html", filled) == (module == "cosmic.template"), module)
    assert(changes(texts, "cosmic.html", (safe:gsub("SafeAttr = string", "SafeAttr = integer"))) == (module ~= "cosmic.template"), module)
  end
end

local function test_two_requires_that_swap_their_modules_are_seen_through_a_circle_of_parts()
  local b = "local C = require(\"c\")\nlocal D = require(\"d\")\nlocal record B\n  record P\n    q?: B.Q\n    v?: C.T\n  end\n" ..
    "  record Q\n    p?: B.P\n    v?: D.T\n  end\nend\nreturn B\n"
  local texts: {string: string} = {
    c = "local record C\n  type T = integer\nend\nreturn C\n", d = "local record D\n  type T = string\nend\nreturn D\n", b = b,
    user = "local B = require(\"b\")\nlocal function f(p: B.P): integer? return p.v end\nreturn f\n",
  }
  assert(changes(texts, "b", (b:gsub("\"c\"", "\"x\""):gsub("\"d\"", "\"c\""):gsub("\"x\"", "\"d\""))))
end

local function test_two_requires_that_swap_their_modules_are_seen_in_one_part_that_names_both()
  local texts: mut {string: string} = {
    c = "local record C\n  type T = integer\nend\nreturn C\n", d = "local record D\n  type T = string\nend\nreturn D\n",
    user = "local B = require(\"b\")\nreturn B.f\n",
  }
  for _, part in ipairs({ "  f: function(x: X.T, y: Y.T)\nend\n", "  f: {X.T: Y.T}\nend\n", "end\nfunction B.f(x: X.T, y: Y.T) end\n" }) do
    local function b(x: string, y: string): string
      return "local X = require(\"" .. x .. "\")\nlocal type Y = require(\"" .. y .. "\")\nlocal record B\n" .. part .. "return B\n"
    end
    texts["b"] = b("c", "d")
    assert(changes(texts, "b", b("d", "c")), part)
  end
end

--- A name may be bound in a record or in a body as well as at the top, and a use at the top sees the last alone.
local function test_a_require_bound_in_another_scope_is_no_other_binding_of_the_name()
  local texts: {string: string} = {
    m = "local record M\n  type T = integer\nend\nreturn M\n", n = "local record N\n  type T = string\nend\nreturn N\n", b = "",
    user = "local B = require(\"b\")\nreturn B.f\n",
  }
  local rest = "local record B\nend\nfunction B.f(x: X.T): X.T return x end\nreturn B\n"
  local function top(module: string): string
    return "local type X = require(\"" .. module .. "\")\n"
  end
  local function inner(module: string): string
    return "local record Q\n  type X = require(\"" .. module .. "\")\n  a: X.T\nend\n"
  end
  local before: mut {string: string} = { m = texts["m"]!, n = texts["n"]!, user = texts["user"]!, b = inner("n") .. top("m") .. rest }
  assert(changes(before, "b", top("n") .. inner("m") .. rest), "a record before and after")
  -- One record inside another, each with a name of its own.
  local function nested(first: string, last: string): string
    return "local record B\n" .. first .. last .. "  f: X.T\nend\nreturn B\n"
  end
  local function member(module: string): string
    return "  type X = require(\"" .. module .. "\")\n"
  end
  local function held(module: string): string
    return "  record Q\n    type X = require(\"" .. module .. "\")\n    a: X.T\n  end\n"
  end
  before["b"] = nested(held("n"), member("m"))
  assert(changes(before, "b", nested(member("n"), held("m"))), "a record of the record")
end

--- A body may bind the name of a template module that the top binds in the other form, which decides whether a function takes a template.
local function test_a_template_module_bound_in_a_body_and_at_the_top_tells_which_is_which()
  for _, module in ipairs({ "cosmic.template", "cosmic.template.html" }) do
    local function b(inner: string, top: string): string
      return "local record B\nend\nlocal function g()\n  " .. inner .. " = require(\"" .. module .. "\")\nend\n" .. top ..
        " = require(\"" .. module .. "\")\nfunction B.show(p: T.Source, data?: any) end\nreturn B\n"
    end
    local texts: {string: string} = { [module] = "local record T\n  type Source = string\nend\nreturn T\n",
      b = b("local type T", "local T"), user = "local B = require(\"b\")\nB.show(\"x\")\nreturn 1\n" }
    assert(changes(texts, "b", b("local T", "local type T")), module)
  end
end

--- Modules that require one another are lowered together, in the order of their names: the source of each is read with any part
--- of one, though the part names none of them, and the order in which another requires them is not.
local function test_the_modules_of_a_circle_are_held_and_not_the_order_into_it()
  local function b(first: string, last: string): string
    return "local type " .. first:upper() .. " = require(\"" .. first .. "\")\nlocal type " .. last:upper() .. " = require(\"" .. last ..
      "\")\nlocal record B\n  a: A.T\n  c: C.T\nend\nreturn B\n"
  end
  local c = "local record C\n  type T = string\nend\nreturn C\n"
  local back = "local type A = require(\"a\")\n"
  local function texts(of_c: string): {string: string}
    return {
      a = "local type C = require(\"c\")\nlocal record A\n  type T = integer\n  c?: C.T\nend\nreturn A\n",
      c = of_c, b = b("a", "c"), user = "local B = require(\"b\")\nreturn B.a\n",
    }
  end
  assert(not changes(texts(back .. c), "b", b("c", "a")), "the order into a circle")
  assert(not changes(texts(c), "b", b("c", "a")), "the order into no circle")
  assert(changes(texts(back .. c), "c", c), "a circle undone")
  assert(changes(texts(c), "c", back .. c), "a circle made")
  -- A body names an alias of another, which is lowered there where it is the first to.
  local body = "local function f() end\n"
  local named = "local function f() local _x: A.T? = nil end\n"
  assert(changes(texts(back .. body .. c), "c", back .. named .. c), "a body of one of a circle")
  assert(not changes(texts(body .. c), "c", (named:gsub("A.T", "integer")) .. c), "a body of one of none")
end

--- A stage of a template written in a call is a call of the function it names, by the import path the source need not require.
local function test_the_function_of_a_template_s_stage_is_read()
  for _, slot in ipairs({ "{{.b | lib.make}}", "{{.b | cosmic.string.upper |lib.make 2}}", "{{if .b}}{{- .b |\n lib.make -}}{{end}}" }) do
    local user = "local Template = require(\"cosmic.template\")\nlocal function f(b: string): string\n  return Template.text([[" .. slot ..
      "]], { b = b })\nend\nreturn f\n"
    assert(moves(user, "lib", "make(): Point", "make(n?: integer): Point"), slot)
    assert(moves(user, "lib", "x: integer", "x: number"), "what the function's type leads to, by " .. slot)
    assert(not moves(user, "lib", "other(): boolean", "other(): boolean?"), "a function it does not name, by " .. slot)
  end
end

--- A stage leads to its module as a `require` does: it may close a circle, and is held where the source is read whole.
local function test_a_stage_of_a_template_leads_to_its_module()
  local function c(slot: string): string
    return "local Template = require(\"cosmic.template\")\nlocal record C\n  type T = integer\nend\nfunction C.f(b: string): string\n" ..
      "  return Template.text(\"" .. slot .. "\", { b = b })\nend\nreturn C\n"
  end
  local texts: {string: string} = { a = "local C = require(\"c\")\nlocal record A\n  x: C.T\nend\nreturn A\n", c = c("{{.b}}"),
    user = "local A = require(\"a\")\nreturn A.x\n" }
  assert(changes(texts, "c", c("{{.b | a.f}}")), "a circle closed by a stage")
  assert(not changes(texts, "c", c("{{.b | d.f}}")), "a stage that closes none")
  local m = "local record M\nend\nfunction M.f(s: string): string return s end\nreturn M\n"
  local odd: {string: string} = { m = m, user = "local _ = require(\"o d\")\n" .. c("{{.b | m.f}}") }
  assert(changes(odd, "m", (m:gsub("s: string", "s: integer"))), "beside a require of a name with a space")
end

--- A name no use follows: the compile is refused where there is no such module.
local function test_a_module_required_and_never_named_is_held_as_there()
  local texts: mut {string: string} = { user = "local _ = require(\"m\")\nreturn 1\n", other = "return 1\n" }
  local m = "local record M\nend\nfunction M.f() end\nreturn M\n"
  assert(changes(texts, "m", m))
  texts["m"] = m
  assert(not changes(texts, "m", (m:gsub("f%(%)", "f(n: integer)"))), "a member none names")
end

--- A type of the record may have the name of one of the source or of an import, and a use after it means it.
local function test_a_declaration_moved_past_a_use_of_its_name_is_seen()
  local function b(first: string, members: string): string
    return "local X = require(\"x\")\n" .. first .. "local record B\n" .. members .. "end\nreturn B\n"
  end
  local x = "local record X\n  type N = integer\nend\nreturn X\n"
  for _, use in ipairs({ "return B.f", "local v: B? = nil\nreturn v" }) do
    local function moved(first: string, before: string, after: string): boolean
      return changes({ x = x, b = b(first, before), user = "local B = require(\"b\")\n" .. use .. "\n" }, "b", b(first, after))
    end
    local top = "local type N = integer\n"
    assert(moved(top, "  h: N\n  f: N\n  type N = string\n", "  h: N\n  type N = string\n  f: N\n"), "over a type of the source")
    assert(moved(top, "  f: N\n  type N = string\n", "  type N = string\n  f: N\n"), "over a type of the source, alone")
    assert(moved("", "  f: X.N\n  record X\n    type N = string\n  end\n", "  record X\n    type N = string\n  end\n  f: X.N\n"),
      "over an import")
    assert(moved("", "  f: function(n: integer): integer\n  f: function(n: number): string\n",
      "  f: function(n: number): string\n  f: function(n: integer): integer\n"), "two overloads")
  end
  local before, after = b("", "  f: integer\n  g: string\n"), b("", "  g: string\n  f: integer\n")
  assert(not changes({ x = x, b = before, user = "local B = require(\"b\")\nreturn B.f\n" }, "b", after),
    "members that name nothing twice")
end

local function test_circles_of_parts_and_of_modules_have_one_digest_from_wherever_the_walk_begins()
  local a = "local B = require(\"b\")\nlocal record A\n  record One\n    two?: A.Two\n  end\n  record Two\n    one?: A.One\n    b?: B.Three\n  end\nend\nreturn A\n"
  local b = "local A = require(\"a\")\nlocal record B\n  record Three\n    one?: A.One\n    n: integer\n  end\nend\nreturn B\n"
  local function user(what: string): string
    return "local A = require(\"a\")\nlocal B = require(\"b\")\nlocal x: " .. what .. "? = nil\nreturn x\n"
  end
  local first: mut {string: string} = { a = a, b = b, one = user("A.One"), three = user("B.Three"), user = "return 1\n" }
  local edited: mut {string: string} = { a = a, b = (b:gsub("n: integer", "n: string")), one = user("A.One"), three = user("B.Three") }
  for _, name in ipairs({ "one", "three" }) do
    assert(digest(first, name) ~= digest(edited, name), name .. " did not see the edit across the circle")
  end
  -- One walk that keeps what it made for the first says the same of the second as a walk begun there.
  local digest_of = digests(first)
  assert((assert(digest_of("one", "one"))) == digest(first, "one"))
  assert((assert(digest_of("three", "three"))) == digest(first, "three"))
end
