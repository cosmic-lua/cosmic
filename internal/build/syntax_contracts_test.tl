--- Tests of [`internal.build.syntax_contracts`]: each program is read by the new checker and the breaches of each rule it says
--- are the ones the test names, and the programs that keep the rules get none, with the places where the checker's types
--- make the result differ named in a test of their own.
local Rules = require("internal.build.contract_rules")
local Fixture = require("internal.build.syntax_typed_fixture")
local SyntaxContracts = require("internal.build.syntax_contracts")
local Test = require("cosmic.test")

Test.policy{
  grants = {
    { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
    { path = "core/syscalls.h", letters = "r" }, { path = "core/process.h", letters = "r" }, { path = "core/socket.h", letters = "r" },
  },
}

local LOG_MODULES <const>: {string: string} = {
  ["cosmic.log"] = Fixture.LOG,
  ["cosmic.failure"] = "local class Failure\n  message: string\nend\nreturn Failure\n",
}

--- What the checker says of `body` after the prelude: its problems.
local function problems_of(body: string, given?: Rules.Exemptions, modules?: {string: string}): {string}
  return Fixture.port(Fixture.PRELUDE .. body, modules or LOG_MODULES, given).problems
end

-- The fixture's session of the standard library and these modules, made as the module loads: a worker runs each test
-- in a copy of itself, so what one test would make and keep, every test would make again.
assert(#problems_of("use(1)") == 0)

--- Programs that breach a rule: the checker refuses each with `wanted` in its words.
local function breaches(wanted: string, bodies: {string})
  for _, body in ipairs(bodies) do
    local found = problems_of(body)
    assert(#found >= 1, "no breach found in:\n" .. body)
    local joined = table.concat(found, "\n")
    assert(joined:find(wanted, 1, true) ~= nil, "expected " .. wanted .. " in:\n" .. joined .. "\nof:\n" .. body)
  end
end

--- Programs that keep the rules: the checker finds nothing.
local function keeps(bodies: {string})
  for _, body in ipairs(bodies) do
    local found = problems_of(body)
    assert(#found == 0, table.concat(found, "\n") .. "\nin:\n" .. body)
  end
end

local function exempting(which: string, keys: {string}): Rules.Exemptions
  local named: mut {string: string} = {}
  for _, key in ipairs(keys) do
    named[key] = "a test's own exemption"
  end
  local out: Rules.Exemptions = { exempt = {}, parsing = {}, casts = {}, modes = {} }
  if which == "exempt" then return { ...out, exempt = named } end
  if which == "parsing" then return { ...out, parsing = named } end
  if which == "modes" then return { ...out, modes = named } end
  return { ...out, casts = named }
end

local function test_a_dropped_error_slot_is_flagged_wherever_it_is_truncated()
  breaches("its error slot is dropped", {
    "local v = get() or 0\nuse(v)", "use(not put())", "if get() then use(1) end", "use(get() == 1)", "use(get(), 1)",
    "local v = get()\nuse(v)", "local v, w = get(), 1\nuse(v, w)", "use((get()))", "use({get()})", "use({1, get()})",
    "print(get())", "use(select(1, get()))", "use(1, get())", "lead(sget())", "maybe(get())",
    "local function va(_v: integer?, _why: string, ...: any) end\nva(get())",
  })
  breaches("its failure is ignored", {
    "put()", "get()", "do put() end", "local function f() put() end\nuse(f)", "use(function() put() end)",
    "if 1 > 0 then put() end", "for _ = 1, 2 do put() end", "while 1 < 0 do put() end",
  })
end

local function test_a_kept_error_slot_is_allowed()
  keeps({
    "local v, err = get()\nuse(v, err)", "local v: integer\nlocal err: string\nv, err = get()\nuse(v, err)",
    "use(assert(get()))", "local function f(): integer?, string return get() end\nuse(f)", "local _, _ = put()",
    "local ok, _ = put()\nuse(ok)", "complain(get())", "log:note(get())", "log.note(log, get())",
    "use(name() or 'y')", "use(not pair())", "name()", "pair()",
    "local function mk(): function(): boolean, string return put end\nlocal _, _ = mk()()",
  })
end

local function test_a_method_is_judged_by_the_function_the_checker_took_for_it()
  local record_source = "local record Obj\n  fetch: function(Obj): integer?, string\n  count: function(Obj): integer\nend\n" ..
    "local o: Obj = { fetch = function(_: Obj): integer?, string return nil, 'x' end," ..
    " count = function(_: Obj): integer return 1 end }\n"
  breaches("o:fetch: its failure is ignored", { record_source .. "o:fetch()" })
  breaches("o:fetch: its error slot is dropped", { record_source .. "use(o:fetch())", record_source .. "local v = o:fetch()\nuse(v)" })
  breaches("o.fetch: its failure is ignored", { record_source .. "o.fetch(o)" })
  keeps({ record_source .. "local a, b = o:fetch()\nuse(a, b)", record_source .. "o:count()\nuse(o:count())" })
  -- a chained call is judged by the result of the one before it
  breaches("its failure is ignored", {
    "local function mk(): function(): boolean, string return put end\nmk()()",
  })
end

local function test_a_failure_carries_no_value()
  breaches("beside its reason", {
    "local function f(): integer?, string\n  local v, err = get()\n  if v == nil then return 0, err end\n" ..
      "  return v, ''\nend\nuse(f)",
    "local function f(): boolean, string\n  local ok, why = put()\n  return ok, why\nend\nuse(f)",
    "local function f(n: integer): integer?, string\n  if n > 0 then return n, nil end\n" ..
      "  return nil, 'not positive'\nend\nuse(f)",
  })
  keeps({
    "local function f(): integer?, string\n  local v, err = get()\n  if v == nil then return nil, err end\n" ..
      "  return v, ''\nend\nuse(f)",
    "local function f(): boolean, string\n  local ok, why = put()\n  if not ok then return false, why end\n" ..
      "  return true, ''\nend\nuse(f)",
    "local function f(): integer?, string\n  local function g(): integer, string return 1, 'two' end\n" ..
      "  use(g)\n  return get()\nend\nuse(f)",
  })
end

local function test_a_reason_is_exactly_a_string()
  breaches("a failure's reason is exactly a string", {
    "local function f(): string?, integer\n  return nil, 127\nend\nuse(f)",
    "local function f(): {string}?, integer | string\n  return nil, 'no'\nend\nuse(f)",
    "local function f(): string?, string?\n  return nil, 'no'\nend\nuse(f)",
  })
  keeps({
    "local function f(): boolean, integer\n  return true, 1\nend\nuse(f)",
    "local function f(): integer?, integer?\n  return nil, nil\nend\nuse(f)",
  })
end

local function test_a_failure_that_cannot_happen_is_not_declared()
  breaches("the declared failure never happens", {
    "local function f(n: integer): integer?, string\n  if n > 0 then return n, '' end\n  return 0, ''\nend\nuse(f)",
    "local function f(n: integer): integer?, string\n  return n + 1, ''\nend\nuse(f)",
  })
  keeps({
    "local function f(n: integer): integer?, string\n  if n > 0 then return n, '' end\n" ..
      "  return nil, 'not positive'\nend\nuse(f)",
    "local function f(): integer?, string\n  return get()\nend\nuse(f)",
  })
end

local function test_a_fallible_function_declares_exactly_two_results()
  breaches("nothing in a third", {
    "local function f(): integer?, string, integer\n  return nil, 'no', 2\nend\nuse(f)",
    "local function f(): boolean, string, integer\n  return false, 'no', 2\nend\nuse(f)",
    "local t = {}\nt.f = function(): integer?, string, integer\n  return nil, 'no', 2\nend\nuse(t)",
    "local function f(): integer?, string...\n  return nil, 'no', 'more'\nend\nuse(f)",
    "local record R end\nfunction R.f(): integer?, string, integer\n  return nil, 'no', 2\nend\nuse(R)",
  })
end

local function test_an_exempt_function_is_not_held_to_the_return_rules()
  local source = "local function f(): integer?, string\n  return 1, 'why'\nend\nuse(f)"
  breaches("beside its reason", { source })
  local found = problems_of(source, exempting("exempt", { "x.tl:f" }))
  assert(#found == 0, table.concat(found, "\n"))
  local nested = "local function f()\n  local function g(): integer?, string return 1, 'x' end\n  use(g)\nend\nuse(f)"
  breaches("a failure answers nil beside its reason", { nested })
  assert(#problems_of(nested, exempting("exempt", { "x.tl:f.g" })) == 0)
end

local function test_an_exemption_of_a_function_that_keeps_the_discipline_is_stale()
  local kept = "local function f(): integer?, string\n  if use(1) then return nil, 'why' end\n  return 1, ''\nend\nuse(f)"
  keeps({ kept })
  local found = problems_of(kept, exempting("exempt", { "x.tl:f" }))
  assert(#found == 1 and found[1]:find("contracts.exempt names x.tl:f, which no longer needs it", 1, true) ~= nil,
    table.concat(found, "\n"))
end

local function test_an_exemption_is_used_by_each_of_rules_2_to_5()
  local refused_by: {string} = {
    "local function f(): integer?, integer\n  return nil, 1\nend\nuse(f)",
    "local function f(): integer?, string, integer\n  return nil, 'no', 1\nend\nuse(f)",
    "local function f(): integer?, string\n  return 1, 'why'\nend\nuse(f)",
    "local function f(): integer?, string\n  return 1, ''\nend\nuse(f)",
  }
  for _, source in ipairs(refused_by) do
    assert(#problems_of(source) >= 1, source)
    local found = problems_of(source, exempting("exempt", { "x.tl:f" }))
    assert(#found == 0, table.concat(found, "\n") .. "\nof:\n" .. source)
  end
  local nested = "local function f()\n  local function g(): integer?, string\n    if use(1) then return nil, 'x' end\n" ..
    "    return 1, ''\n  end\n  use(g)\nend\nuse(f)"
  local found = problems_of(nested, exempting("exempt", { "x.tl:f.g" }))
  assert(#found == 1 and found[1]:find("contracts.exempt names x.tl:f.g, which no longer needs it", 1, true) ~= nil,
    table.concat(found, "\n"))
end

local function test_a_quiet_records_method_may_stand_alone_and_a_record_named_like_it_may_not()
  local source = 'local Log = require("cosmic.log")\nlocal logger = Log.new()\n'
  keeps({ source .. "logger:say('hello')", source .. "do logger:say('trouble') end", source .. "use(logger:say('hello'))" })
  breaches("its failure is ignored", {
    source .. "logger:flush()",
    "local Failure = require('cosmic.failure')\nlocal record Logger\n  say: function(Logger, string): Failure?\nend\n" ..
      "local logger: Logger = { say = function(_: Logger, _l: string): Failure? return nil end }\n" ..
      "logger:say('hello')",
  })
end

local function test_a_lone_failure_is_not_dropped_by_a_statement()
  local flush = 'local Log = require("cosmic.log")\nlocal logger = Log.new()\n'
  keeps({
    flush .. "local why = logger:flush()\nuse(why)", flush .. "local _ = logger:flush()", flush .. "use(logger:flush())",
    flush .. "local function f(): boolean return logger:flush() == nil end\nuse(f)",
  })
  breaches("its failure is ignored", { flush .. "logger:flush()", flush .. "if true then logger:flush() end" })
end

local function test_a_reason_is_never_read_for_what_it_says()
  local read = "a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  breaches(read, {
    bound .. "use(v, err:find('x'))", bound .. "use(v, err:match('x'))", bound .. "use(v, string.find(err, 'x'))",
    bound .. "use(v, err == 'timeout')", bound .. "use(v, err ~= 'timeout')", bound .. "use(v, (err):find('x'))",
    bound .. "use(v, tostring(err):find('x'))", bound .. "use(v, err:lower():find('x'))",
    bound .. "use(v, tostring(err) == 'x')", bound .. "local why = err\nuse(v, why:find('x'))",
    bound .. "local why = err\nlocal again = why\nuse(v, again == 'x')", bound .. "local a, why = v, err\nuse(a, why:find('x'))",
    bound .. "local why: string\nwhy = tostring(err)\nuse(v, why:sub(1, 2))",
    "local TIMEOUT <const> = 'timeout'\n" .. bound .. "use(v, err == TIMEOUT)", bound .. "use(v, err < 'm')",
    "local v, err = get()\ndo local err = name() use(err:find('x')) end\nuse(v, err:find('x'))",
    "local v, err = get()\nlocal err2 = err:find('x')\nuse(v, err2)",
    "local v, err = get()\ndo local err = err:sub(1, 2) use(err) end\nuse(v)",
    "local v, err = get()\nif v == nil then\n  v, err = get()\nend\nuse(v, err:find('x'))",
    "local v: integer?\nlocal err = ''\nif name() == 'a' then\n  v, err = get()\nend\nuse(v, err:match('x'))",
    "local v, err = get()\nif v == nil then\n  err = name()\nend\nuse(v, err:find('x'))",
    -- an inner block's store is followed by the binding it stores into, and so is a copy it makes of a reason
    "local why = name()\nif name() == 'a' then\n  local v, err = get()\n  use(v)\n  why = err\nend\nuse(why:find('x'))",
    "repeat\n  local v, err = get()\n  use(v)\nuntil err:find('x')",
  })
  keeps({
    bound .. "use(v, err == '', err ~= '', '' == err)", bound .. "if err then use(v) end",
    bound .. "use(v, 'get: ' .. err, string.format('%s', err), #err > 0)", bound .. "complain(v, err)",
    bound .. "use(v, err:gsub('\\n', ' '))", bound .. "use(v, tostring(err) .. '!', err:lower())",
    bound .. "local why = 'get: ' .. err\nuse(v, why:find('x'))", bound .. "local why = err\nwhy = name()\nuse(v, why:find('x'))",
    "local s = name()\nuse(s:find('x'))",
    "local function two(): string, string return 'a', 'b' end\nlocal a, b = two()\nuse(a, b:find('b'))",
    "local v, err = get()\nerr = name()\nuse(v, err:find('x'))",
    "local v, err = get()\nuse(v, function(err: string): boolean\n  return err:find('x') ~= nil\nend)",
    "local v, err = get()\nuse(v)\nfor _, err in ipairs({'a'}) do use(err:find('a')) end",
    "local err = name()\ndo local v, err = get() use(v, err) end\nuse(err:find('x'))",
    "local err = name()\ndo\n  local v, err2 = get()\n  do\n    local err: string\n    v, err = get()\n    use(err2)\n  end\n" ..
      "  use(v)\nend\nuse(err:find('x'))",
    "local err = name()\nif name() == 'a' then\n  err = name()\nend\nuse(err:find('x'))",
    "local err = name()\ndo local v, err = get() use(v, err) end\nlocal e = err:find('x')\nuse(e)",
    "local err = name()\nif name() == 'a' then\n  local v: integer?\n  local err: string\n  v, err = get()\n  use(v, err)\nend\n" ..
      "use(err:find('x'))",
    "repeat\n  local v, err = get()\n  use(v)\n  err = name()\nuntil err:find('x')",
    "local s = name()\n" .. string.rep("if name() == 'a' then s = s:lower() end\n", 40) .. "use(s:find('x'))",
    "local Poll = { TIMEOUT = 'timed out', CANCELLED = 'cancelled', OTHER = 'x' }\n" .. bound ..
      "use(v, err == Poll.TIMEOUT, Poll.CANCELLED ~= err)",
  })
  breaches(read, { "local Poll = { TIMEOUT = 'timed out', CANCELLED = 'cancelled', OTHER = 'x' }\n" .. bound ..
      "use(v, err == Poll.OTHER)" })
  -- a reason reached without a name drops its slot
  breaches("its error slot is dropped", { "use(select(2, get()) == 'none')" })
  local source = "local function f()\n  local v, err = get()\n  use(v, err:find('x'))\nend\nuse(f)"
  assert(#problems_of(source, exempting("parsing", { "x.tl:f" })) == 0)
  local nested = "local function f()\n  local function g()\n    local v, err = get()\n    use(v, err:find('x'))\n  end\n" ..
    "  use(g)\nend\nuse(f)"
  assert(#problems_of(nested, exempting("parsing", { "x.tl:f.g" })) == 0)
end

--- The words of a [`cosmic.failure`] record are a reason wherever the record came from: a call, a parameter, a field.
local function test_the_message_of_a_failure_is_never_read_for_what_it_says()
  local modules = { ["cosmic.log"] = Fixture.LOG,
    ["cosmic.failure"] = "local class Failure\n  kind: string\n  message: string\nend\nreturn Failure\n" }
  local bound = "local Failure = require('cosmic.failure')\nlocal record Other\n  message: string\nend\n" ..
    "local record Kept\n  why?: Failure\nend\n" ..
    "local function f(why: Failure, maybe: Failure | string, other: Other, kept: Kept)\n"
  for _, body in ipairs({
      "use(why.message:find('x'))", "use(why.message == 'x')", "use(why['message']:match('x'))",
      "local words = why.message\n  use(words:sub(1, 2))", "local given = kept.why\n  if given ~= nil then use(given.message:find('x')) end",
      "use(kept.why!.message:find('x'))", "if maybe is Failure then use(maybe.message:find('x')) end",
  }) do
    local found = problems_of(bound .. "  " .. body .. "\nend\nuse(f)", nil, modules)
    assert(#found == 1 and found[1]:find("a failure's reason is read for what it says", 1, true) ~= nil,
      body .. ": " .. table.concat(found, "\n"))
  end
  for _, body in ipairs({
      "use('get: ' .. why.message, why.message == '')", "use(why.kind == 'timeout', why.kind:find('x'))",
      "use(other.message:find('x'))", "use(kept.why ~= nil and kept.why.message == why.message)",
  }) do
    local found = problems_of(bound .. "  " .. body .. "\nend\nuse(f)", nil, modules)
    assert(#found == 0, body .. ": " .. table.concat(found, "\n"))
  end
end

local function test_a_cast_is_flagged_where_no_function_may_cast()
  local cast = "a cast tells the checker what it could not prove"
  breaches("f: " .. cast, { "local function f(v: any): integer return v as integer end\nuse(f)",
    "local f = function(v: any): integer return v as integer end\nuse(f)" })
  breaches("the top level: " .. cast, { "local t: {any} = {}\nuse(t[1] as string)", "use({} as {string})",
    "local other: any = select(1, ...)\nuse(other as {string})" })
  breaches("r.g: " .. cast, { "local r: {string: function(any): integer} = {}\nr.g = function(v: any): integer return v as integer end" })
  breaches("t.g: " .. cast, { "local t = { g = function(v: any): integer return v as integer end }\nuse(t)" })
  breaches("R.m: " .. cast, { "local record R end\nfunction R.m(v: any): integer return v as integer end" })
  breaches("f.g: " .. cast, { "local function f()\n  local function g(v: any): integer return v as integer end\n  use(g)\nend\nuse(f)" })
  keeps({
    "local t: {any} = {}\nlocal v = t[1]\nif v is string then use(v) end",
    "local extra: any = select(2, ...)\nuse(extra as {string})",
    "local extra: any = select(2, ...)\nif extra is {string} then use(1) else use((extra) as {string}) end",
  })
  -- the raw module is told by its binding: one assigned anything else, or a local that only shares its name, is no longer it
  breaches("the top level: " .. cast, { "local extra: any = select(2, ...)\nextra = name()\nuse(extra as {string})",
    "local extra: any = select(2, ...)\nuse(extra)\ndo\n  local extra: any = name()\n  use(extra as {string})\nend" })
  breaches("f: " .. cast, { "local extra: any = select(2, ...)\nlocal function f(): {string} return extra as {string} end\nuse(f)" })
  local source = "local function f(v: any): integer return v as integer end\nlocal g = function(v: any): string return v as string end\nuse(f, g)"
  local one = problems_of(source, exempting("casts", { "x.tl:f" }))
  assert(#one == 1 and one[1]:find("g: " .. cast, 1, true) ~= nil, table.concat(one, "\n"))
  assert(#problems_of(source, exempting("casts", { "x.tl:f", "x.tl:g" })) == 0)
end

local function test_an_exemption_no_check_needs_is_refused()
  local unused = "which no longer needs it"
  for _, which in ipairs({ "casts", "parsing", "exempt", "modes" }) do
    local found = problems_of("use(1)", exempting(which, { "x.tl:gone" }))
    assert(#found == 1 and found[1]:find("contracts." .. which .. " names x.tl:gone, " .. unused, 1, true) ~= nil, table.concat(found, "\n"))
    local stubbed = problems_of("use(1)", exempting(which, { "internal/build/importer.tl:generate" }))
    assert(#stubbed == 1 and stubbed[1]:find("names internal/build/importer.tl:generate", 1, true) ~= nil, table.concat(stubbed, "\n"))
  end
end

local function test_a_type_repeating_its_module_is_flagged()
  local stutters = "a type repeats its module's name"
  breaches("Zip.ZipReader: " .. stutters .. ", which every use already says (type_stutter): call it Zip.Reader", {
    "local record Zip\n  record ZipReader\n    n: integer\n  end\nend\nreturn Zip",
  })
  breaches("Zip.Zip: " .. stutters, { "local record Zip\n  enum Zip\n    \"a\"\n  end\nend\nreturn Zip" })
  breaches("zip.ZipKind: " .. stutters, { "local record zip\n  type ZipKind = string\nend\nreturn zip" })
  breaches("Zip.Entry.ZipKind: " .. stutters, {
    "local record Zip\n  record Entry\n    enum ZipKind\n      'a'\n    end\n  end\nend\nreturn Zip" })
  breaches("Sqlite.SQLiteHandle: " .. stutters, { "local record Sqlite\n  record SQLiteHandle\n    n: integer\n  end\nend\nreturn Sqlite" })
  breaches("layout.LayoutRule: " .. stutters, {
    "local record Layout\n  record LayoutRule\n    n: integer\n  end\nend\nlocal layout: Layout = {}\nreturn layout" })
  keeps({
    "local record Log\n  record Logger\n    n: integer\n  end\n  record Reader\n    n: integer\n  end\n  LogLevel: integer\nend\nreturn Log",
    "local record Zip\n  record ZipReader\n    n: integer\n  end\nend\nlocal record Other\nend\nuse(Zip)\nreturn Other",
  })
end

local function test_a_string_mode_is_flagged_and_a_string_that_is_no_mode_is_allowed()
  local modal = "is a closed set of modes"
  local options = "local record Options\n  links: string\nend\n"
  breaches("Options.links: a string compared with \"create\", \"skip\" " .. modal, {
    options .. "local function f(o: Options)\n  if o.links == 'skip' then use(1) elseif o.links ~= 'create' then use(2) end\nend\nuse(f)",
    options .. "local function f(o: Options)\n  local mode = o.links or 'skip'\n  if mode == 'create' then use(1) end\nend\nuse(f)",
    "local record Options\n  links: string?\nend\nlocal function f(o: Options)\n" ..
      "  if o.links == 'skip' or o.links == 'create' then use(1) end\nend\nuse(f)",
    options .. "local function f(o: Options)\n  local m: string\n  m = o.links\n  if m == 'skip' or m == 'create' then use(1) end\nend\nuse(f)",
  })
  breaches("R.WriterOptions.method: a string compared with \"deflate\", \"store\" " .. modal, {
    "local record R\n  record WriterOptions\n    method: string\n  end\nend\n" ..
      "local function g(name: string)\n  if name == 'store' then use(1) elseif name == 'deflate' then use(2) end\nend\n" ..
      "local function f(o: R.WriterOptions)\n  g(o.method)\nend\nuse(f)",
  })
  keeps({
    options .. "local function f(o: Options)\n  if o.links == 'create' or o.links == '' then use(1) end\nend\nuse(f)",
    "local enum Links\n  'skip'\n  'create'\nend\nlocal record Options\n  links: Links\nend\n" ..
      "local function f(o: Options)\n  if o.links == 'skip' or o.links == 'create' then use(1) end\nend\nuse(f)",
    "local record Options\n  path: string\nend\nlocal function f(o: Options)\n  use(o.path .. '/x')\nend\nuse(f)",
    "local record Entry\n  kind: string\nend\nlocal function f(e: Entry)\n  if e.kind == 'a' or e.kind == 'b' then use(1) end\nend\nuse(f)",
    "local record Options\n  kind: string\nend\nlocal record Other\n  kind: string\nend\n" ..
      "local function f(o: Options, e: Other)\n  if e.kind == 'a' or e.kind == 'b' then use(o.kind) end\nend\nuse(f)",
    options .. "local function f(o: Options)\n  local m = o.links\n  if m == 'skip' then use(1) end\nend\n" ..
      "local function g(m: string)\n  if m == 'a' or m == 'b' then use(2) end\nend\nuse(f, g)",
    options .. "local function f(o: Options)\n  local m = o.links\n  if m == 'skip' then use(1) end\n" ..
      "  local m2 = m\n  local m = 'x'\n  if m == 'a' or m == 'b' then use(m2) end\nend\nuse(f)",
  })
  local source = options .. "local function f(o: Options)\n  if o.links == 'skip' or o.links == 'create' then use(1) end\nend\nuse(f)"
  assert(#problems_of(source, exempting("modes", { "x.tl:Options.links" })) == 0)
end

local function test_an_exported_tuple_is_flagged_and_a_single_result_or_failure_pair_is_allowed()
  local tuple = "an exported function answers one result"
  breaches("M.split: " .. tuple, { "local record M end\nfunction M.split(): string, string\n  return 'a', 'b'\nend\nreturn M" })
  breaches("M.f: " .. tuple, {
    "local record M\n  f: function(): string, string\nend\nlocal function f(): string, string return 'a', 'b' end\nM.f = f\nreturn M",
  })
  breaches(tuple, {
    "local record M end\nfunction M.pair(): boolean, integer\n  return true, 1\nend\nreturn M",
    "local record M end\nfunction M.all(): string...\n  return 'a', 'b'\nend\nreturn M",
    "local record M end\nfunction M.twice<T>(x: T): T, T\n  return x, x\nend\nreturn M",
  })
  -- A value and an optional reason want the reason declared `string`, which is told once, and no record.
  local reason = "a failure's reason is exactly a string"
  for _, program in ipairs({
      "local record M end\nfunction M.half(n: integer): (integer?, string?)\n  if n > 1 then return n, nil end\n  return nil, 'odd'\nend\nreturn M",
      "local class M\n  function half(self): (integer?, string?)\n    return nil, 'odd'\n  end\nend\nreturn M",
      "local record M\n  half: function(integer): (integer?, string?)\nend\nreturn M",
  }) do
    local said = problems_of(program)
    assert(#said == 1 and tostring(said[1]):find(reason, 1, true) ~= nil, table.concat(said, "\n"))
  end
  breaches("M.f: " .. tuple, { "local record M end\nfunction M.f(): (integer?, integer?)\n  return nil, 1\nend\nreturn M" })
  breaches("M.R.pair: " .. tuple, {
    "local record M\n  record R\n    n: integer\n    pair: function(R): integer, integer\n  end\nend\nreturn M",
  })
  keeps({
    "local record M end\nfunction M.one(): string\n  return 'a'\nend\nfunction M.read(): string?, string\n  return sget()\nend\n" ..
      "function M.write(): boolean, string\n  return put()\nend\nreturn M",
    "local record M end\nlocal function split(): string, string\n  return 'a', 'b'\nend\nfunction M.first(): string\n" ..
      "  local a, _ = split()\n  return a\nend\nreturn M",
  })
  assert(#problems_of("local record M end\nfunction M.split(): string, string\n  return 'a', 'b'\nend\nreturn M",
    exempting("exempt", { "x.tl:M.split" })) == 0)
end

local function test_every_rule_judged_a_place_in_the_programs_it_read()
  local source = Fixture.PRELUDE .. table.concat({
    "local record Options\n  mode: string\nend",
    "get()",
    "local function f(o: Options): integer?, string",
    "  local v, err = get()",
    "  if o.mode == 'a' or o.mode == 'b' then use(err:find('x')) end",
    "  use(v as any)",
    "  return nil, 'no'",
    "end",
    "local record Zip\n  record ZipReader end\n  open: function(): string, string\nend",
    "function Zip.flag(): boolean\n  return true\nend",
    "return Zip",
  }, "\n")
  local said = Fixture.port(source, LOG_MODULES)
  for _, rule in ipairs(SyntaxContracts.rules) do
    assert((said.sites[rule] or 0) > 0, "the rule " .. rule .. " judged nothing")
  end
end

--- The bindings of C are typed from the declarations the build derives from their headers, so the rules judge their calls as
--- any other: a dropped slot, a reason parsed, a bare boolean over a binding (rule 11), and a stand-in for a binding.
local function test_the_calls_of_a_binding_of_c_are_judged_as_any_others_are()
  local sys = "local sys = require('cosmic.sys')\n"
  breaches("sys.unlink: its failure is ignored", { sys .. "sys.unlink('x')" })
  breaches("its error slot is dropped", {
    sys .. "local v = sys.stat('x')\nuse(v)", sys .. "use(not sys.unlink('x'))", sys .. "use(sys.stat('x'), 1)",
  })
  breaches("a failure's reason is read for what it says", {
    sys .. "local v, err = sys.stat('x')\nuse(v, err:find('x'))", sys .. "local ok, err = sys.unlink('x')\nuse(ok, err == 'gone')",
  })
  keeps({
    sys .. "local v, err = sys.stat('x')\nuse(v, err)", sys .. "local _, _ = sys.unlink('x')",
    sys .. "local ok, err, errno = sys.unlink('x')\nuse(ok, err, errno)",
  })
end

--- A table of C bindings the program holds as a module that declares no table is told, not dropped from the contract:
--- its calls would go unjudged without a word. A program without the module judges nothing of it, and says nothing.
local function test_a_binding_the_program_holds_without_a_table_is_told_by_name()
  local lost = Fixture.port(Fixture.PRELUDE .. "local sys = require('cosmic.sys')\nreturn sys\n",
    { ["cosmic.sys"] = "local n: integer = 1\nreturn n\n" }, nil)
  local told = table.concat(lost.problems, "\n")
  assert(told:find("cosmic.sys is a table of C bindings, but the program holds", 1, true) ~= nil and
      told:find("declares no table", 1, true) ~= nil, told)
  local absent = Fixture.port(Fixture.PRELUDE .. "local record M end\nreturn M\n", {}, nil)
  assert(#absent.problems == 0, table.concat(absent.problems, "\n"))
end

--- A declaration that declares itself a binding (`--- @kind binding`) is held to the contract as the generated tables are:
--- an exported function that returns a bare boolean over one of its calls (rule 11) is a breach through it and none
--- through a declaration without the line.
local function test_a_declaration_that_declares_itself_a_binding_is_held_to_the_contract()
  local declaration = "local record Drv\n  poke: function(string): boolean, string, integer\nend\nDrv.poke = error()\nreturn Drv\n"
  local call = "local drv = require('my.drv')\nlocal record M end\nfunction M.rm(p: string): boolean\n" ..
    "  local ok, _ = drv.poke(p)\n  return ok\nend\nreturn M\n"
  local plain = problems_of(call, nil, { ["my.drv"] = declaration })
  assert(#plain == 0, table.concat(plain, "\n"))
  local held = problems_of(call, nil, { ["my.drv"] = "--- @kind binding\n" .. declaration })
  assert(table.concat(held, "\n"):find("calls my.drv.poke itself and answers a bare boolean", 1, true) ~= nil,
    table.concat(held, "\n"))
end

local function test_an_exported_bare_boolean_over_a_binding_is_flagged()
  local sys = "local sys = require('cosmic.sys')\nlocal record M end\n"
  local bare = "calls cosmic.sys.unlink itself and answers a bare boolean"
  breaches("M.rm: " .. bare, {
    sys .. "function M.rm(p: string): boolean\n  local ok, _ = sys.unlink(p)\n  return ok\nend\nreturn M",
    "local sys = require('cosmic.sys')\nlocal record M\n  rm: function(string): boolean\nend\n" ..
      "function M.rm(p: string): boolean\n  local ok, _ = sys.unlink(p)\n  return ok\nend\nreturn M",
  })
  -- a local function stored into the export (a module that returns a constructor with no declaration is `export_not_declared`)
  breaches(bare, {
    sys .. "local function rm(p: string): boolean\n  local ok, _ = sys.unlink(p)\n  return ok\nend\n" ..
      "local record N\n  rm: function(string): boolean\nend\nlocal n: N = { rm = rm }\nuse(M)\nreturn n",
  })
  keeps({
    sys .. "function M.rm(p: string): boolean, string\n  local ok, err = sys.unlink(p)\n  if not ok then return false, err end\n" ..
      "  return true, ''\nend\nreturn M",
    -- a binding called from a function nested in it is that function's
    sys .. "function M.later(p: string): boolean\n  use(function(): boolean\n    local ok, _ = sys.unlink(p)\n    return ok\n  end)\n" ..
      "  return true\nend\nreturn M",
    -- a local wrapper is not what the module returns
    sys .. "local function rm(p: string): boolean\n  local ok, _ = sys.unlink(p)\n  return ok\nend\nuse(rm)\nreturn M",
  })
  local exempt = sys .. "function M.rm(p: string): boolean\n  local ok, _ = sys.unlink(p)\n  return ok\nend\nreturn M"
  assert(#problems_of(exempt, exempting("exempt", { "x.tl:M.rm" })) == 0)
end

local function test_the_raw_process_table_is_held_as_the_syscall_table_is()
  local process = "local process = require('internal.cosmic.process')\n"
  keeps({
    process .. "local spawn = process.spawn\nprocess.spawn = function(options: process.SpawnOptions): integer?, string, integer\n" ..
      "  local pid, trouble, errno = spawn(options)\n  return pid, trouble, errno\nend",
  })
  breaches("M.adopt: calls internal.cosmic.process.subreaper itself and answers a bare boolean", {
    process .. "local record M end\nfunction M.adopt(): boolean\n  local ok, _ = process.subreaper()\n  return ok\nend\nreturn M",
  })
end

--- A function stored into a field of a table of C bindings keeps the binding's third slot, known by the type of the field's
--- owner whatever the owner is called, and a table of our own does not.
local function test_a_function_stored_into_a_table_of_c_bindings_keeps_the_bindings_third_slot()
  local third = "nothing in a third"
  local sys = "local sys = require('cosmic.sys')\nlocal unlink = sys.unlink\n"
  local stand_in = "function(p: string): boolean, string, integer\n"
  keeps({
    sys .. "sys.unlink = " .. stand_in .. "  return unlink(p)\nend\n",
    -- one that hands the binding's whole result on as three names is not read for rule 2 either
    sys .. "sys.unlink = " .. stand_in .. "  local a, b, c = unlink(p)\n  return a, b, c\nend\n",
  })
  breaches(third, { "local t: {string: function(string): boolean, string, integer} = {}\nt.unlink = function(p: string): boolean, string, integer\n" ..
      "  return false, p, 1\nend\nuse(t)\n" })
end

--- Deliberate difference of what a function is: an overloaded callee is judged by the overload taken (but for `assert`, which
--- returns what it is given).
local function test_an_overloaded_callee_is_judged_by_the_overload_taken_but_assert_is_never_a_failure_of_its_own()
  local found = Fixture.port(Fixture.PRELUDE .. "assert(put())\nassert(get())\n", LOG_MODULES)
  assert(#found.problems == 0, table.concat(found.problems, "\n"))
end

local ONE_RESULT <const> = "an exported function answers one result"

--- The first problem of `found`, "" where there is none.
local function first_problem(found: Fixture.Said): string
  return found.problems[1] or ""
end

--- What the port says of a module whose record `M` has the field `field` after `before`.
local function exported(before: string, field: string, modules?: {string: string}, given?: Rules.Exemptions): Fixture.Said
  return Fixture.port(Fixture.PRELUDE .. before .. "local record M\n  " .. field .. "\nend\nreturn M\n", modules or LOG_MODULES, given)
end

--- A field of a record `M`, and the text before the record that its type names.
local record Form
  before: string
  field: string
end

--- A field of a function type is a function the module exports, written as the type or as a name that stands for it: a type
--- of the module, of the record, one that names another, or one of another module's record.
local function test_an_exported_field_is_judged_by_its_function_type_however_the_type_is_written()
  local inline = exported("", "spread: function(string): string, string")
  assert(#inline.problems == 1 and first_problem(inline):find("M.spread: " .. ONE_RESULT, 1, true) ~= nil,
    table.concat(inline.problems, "\n"))
  local named: {Form} = {
    { before = "local type Spread = function(string): string, string\n", field = "spread: Spread" },
    { before = "local type Spread = function(string): string, string\nlocal type Other = Spread\n", field = "spread: Other" },
    { before = "", field = "type Spread = function(string): string, string\n  spread: Spread" },
    { before = "", field = "type Spread = function(string): string...\n  spread: Spread" },
  }
  for _, form in ipairs(named) do
    local found = exported(form.before, form.field)
    assert(#found.problems == 1 and first_problem(found):find("M.spread: " .. ONE_RESULT, 1, true) ~= nil,
      form.field .. "\n" .. table.concat(found.problems, "\n"))
  end
  local modules: {string: string} = {
    ["cosmic.log"] = Fixture.LOG,
    spreads = "local record Spreads\n  type Spread = function(string): string, string\nend\nreturn Spreads\n",
  }
  local imported = exported("local type Spreads = require('spreads')\n", "spread: Spreads.Spread", modules)
  assert(#imported.problems == 1 and first_problem(imported):find("M.spread: " .. ONE_RESULT, 1, true) ~= nil,
    table.concat(imported.problems, "\n"))
  -- the exemption of the field covers it, and is used
  local exempt = exported("local type Spread = function(string): string, string\n", "spread: Spread", nil,
    exempting("exempt", { "x.tl:M.spread" }))
  assert(#exempt.problems == 0 and #exempt.used == 1, table.concat(exempt.problems, "\n") .. tostring(#exempt.used))
end

local function test_an_exported_field_that_may_be_any_of_several_function_types_is_judged_by_each()
  local before = "local type Spread = function(string): string, string\nlocal type One = function(string): string\n"
  for _, field in ipairs({ "either: Spread | One", "either: One | Spread" }) do
    local found = exported(before, field)
    assert(#found.problems == 1 and first_problem(found):find("M.either: " .. ONE_RESULT, 1, true) ~= nil,
      field .. "\n" .. table.concat(found.problems, "\n"))
  end
  -- two members that return several results are one problem
  local twice = exported(before .. "local type Third = function(string): integer, integer\n", "either: Spread | Third")
  assert(#twice.problems == 1, table.concat(twice.problems, "\n"))
  local kept = exported(before .. "local type Other = function(string): string?, string\n", "either: One | Other")
  assert(#kept.problems == 0, table.concat(kept.problems, "\n"))
  -- a function of one of them is judged as a function of its own
  assert(#exported(before, "either?: Spread").problems == 1)
end

local function test_an_exported_field_of_a_function_type_that_answers_one_result_or_a_failure_is_allowed_by_any_name()
  local allowed: {Form} = {
    { before = "local type One = function(string): string\n", field = "one: One" },
    { before = "local type Pair = function(string): string?, string\n", field = "pair: Pair" },
    { before = "local type Effect = function(string): boolean, string\n", field = "effect: Effect" },
    { before = "local type Nothing = function(string)\n", field = "nothing: Nothing" },
    { before = "", field = "type Hint = function(string): string\n  hint: Hint" },
    -- a name that is no function type
    { before = "local record Other\n  n: integer\nend\n", field = "other: Other" },
    { before = "local type Names = {string}\n", field = "names: Names" },
    -- the function it returns is a value: its definition is judged where it is written, by the rules of any function
    { before = "local type Pair = function(): string, string\n", field = "make: function(): Pair" },
  }
  for _, form in ipairs(allowed) do
    local found = exported(form.before, form.field)
    assert(#found.problems == 0, form.field .. "\n" .. table.concat(found.problems, "\n"))
  end
  -- every rule judged the field: a place for rule 10 for each
  local judged = exported("local type One = function(string): string\n", "one: One")
  assert((judged.sites["exports"] or 0) == 1, tostring(judged.sites["exports"]))
end

--- A result typed by a binding of C's record is a fallible function's, and an `invalid` one (a type that failed to lower) is
--- taken for a type that admits nil.
local function test_a_result_typed_by_a_binding_of_c_admits_nil()
  keeps({ "local sys = require('cosmic.sys')\nlocal record M end\nfunction M.stat(p: string): sys.Stat?, string\n  return nil, p\nend\nreturn M" })
  local unknown = Fixture.port(Fixture.PRELUDE .. "local record M end\nfunction M.stat(p: string): Nowhere?, string\n  return nil, p\nend\nreturn M\n",
    LOG_MODULES)
  assert(#unknown.problems == 0, table.concat(unknown.problems, "\n"))
end

local function test_a_reason_is_followed_into_a_field_and_out_of_it()
  local read = "a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  local record_source = "local record R\n  e: string\n  n: integer?\nend\nlocal r: R = { e = '' }\n"
  breaches("r.e: " .. read, {
    record_source .. bound .. "r.e = err\nuse(v, r.e:find('x'))",
    record_source .. "r.n, r.e = get()\nuse(r.e == 'x')",
    record_source .. bound .. "r = { e = err }\nuse(v, r.e:find('x'))",
    record_source .. bound .. "r['e'] = tostring(err)\nuse(v, r.e:find('x'))",
    -- no order of the stores: another function may run one between
    record_source .. "local function reads(): boolean\n  return r.e:find('x') ~= nil\nend\n" .. bound .. "r.e = err\nuse(v, reads)",
    record_source .. bound .. "r.e = err\nr.e = ''\nuse(v, r.e:find('x'))",
  })
  breaches(read, {
    record_source .. bound .. "local other: R = { e = err }\nuse(v, other, r.e:find('x'))",
    record_source .. bound .. "local rs: {R} = { { e = err } }\nuse(v, rs, r.e:find('x'))",
    record_source .. bound .. "local function made(): R return { e = err } end\nuse(v, made, r.e:find('x'))",
    record_source .. bound .. "r.e = err\nuse(v, r['e']:find('x'))",
    record_source .. bound .. "r.e = err\nlocal why = r.e\nuse(v, why:find('x'))",
    record_source .. bound .. "r.e = err\nlocal maybe_r: R? = if v ~= nil then r else nil end\n" ..
      "if maybe_r ~= nil then use(maybe_r.e:find('x')) end",
    record_source .. bound .. "r.e = err\nuse(v, (r).e:find('x'))",
    -- a table with no declared type is known by the name that holds it
    bound .. "local m: mut {string: string} = {}\nm = { ['e'] = err }\nuse(v, (m['e'] or ''):find('x'))",
    bound .. "local m: mut {string: {string: string}} = {}\nm['a'] = { e = err }\nuse(v, (m['a']!['e'] or ''):find('x'))",
    "local m: mut {string: string} = {}\n" .. bound .. "m['e'] = err\nuse(v, (m['e'] or ''):find('x'))",
    bound .. "local m: {string: string} = { e = err }\nuse(v, (m['e'] or ''):find('x'))",
    -- a table in a table, by the path of keys that reaches it
    bound .. "local m: {string: {string: string}} = { a = { e = err } }\nuse(v, (assert(m['a'])['e'] or ''):find('x'))",
    bound .. "local m: {string: {string: string}} = { a = { e = err } }\nuse(v, (m['a']!['e'] or '') == 'x')",
    bound .. "local m: {string: {string: string}} = { a = { e = err } }\nif m['a'] ~= nil then use(v, (m['a']['e'] or '') == 'x') end",
  })
  keeps({
    record_source .. bound .. "r.e = err\nuse(v, r.e == '', 'get: ' .. r.e, #r.e > 0)",
    record_source .. bound .. "r.e = 'get: ' .. err\nuse(v, r.e:find('x'))",
    record_source .. "r.e = name()\nuse(r.e:find('x'))",
    -- a field of the same name of another record, declared under the same name in another scope, or of another table
    record_source .. bound .. "r.e = err\nlocal function f()\n  local record R\n    e: string\n  end\n" ..
      "  local q: R = { e = name() }\n  use(q.e:find('x'))\nend\nuse(v, f)",
    "local m: mut {string: string} = {}\nlocal o: mut {string: string} = {}\n" .. bound ..
      "m['e'] = err\no['e'] = name()\nuse(v, (o['e'] or ''):find('x'))",
    -- two fields given each other hold no reason
    record_source .. "local record Q\n  held: string\nend\nlocal q: Q = { held = '' }\nr.e = q.held\nq.held = r.e\nuse(r.e:find('x'))",
  })
end

--- Each field here is given what the next one holds, in both orders of the source, by a name and by the field itself.
local function test_a_reason_is_followed_through_a_chain_of_fields()
  local names = { "a", "b", "c", "d", "e", "f" }
  local declared = "local record R\n"
  local up: mut {string} = {}
  local down: mut {string} = {}
  for i, field in ipairs(names) do
    declared = declared .. "  " .. field .. ": string?\n"
    local after = names[i + 1]
    if after ~= nil then
      up[#up + 1] = "r." .. field .. " = r." .. after .. "\n"
      table.insert(down, 1, "do local held = r." .. field .. " r." .. after .. " = held end\n")
    end
  end
  declared = declared .. "end\nlocal r: R = {}\nlocal v, err = get()\n"
  breaches("r.a: a failure's reason", { declared .. table.concat(up) .. "r.f = err\nuse(v, r.a == 'x')" })
  breaches("r.f: a failure's reason", { declared .. table.concat(down) .. "r.a = err\nuse(v, r.f == 'x')" })
end

local function test_a_reason_is_not_seen_where_the_value_read_cannot_hold_one()
  local bound = "local v, err = get()\n"
  keeps({
    -- a store after the read, whose loop may never come round to it
    "local why = ''\nwhile true do\n  use(why:find('x'))\n  local v, err = get()\n  if v == nil then\n    why = err\n    break\n  end\nend",
    -- a field of a generic record that holds no text here
    "local record Box<T>\n  held: T\nend\n" .. bound .. "local a: Box<string> = { held = err }\nlocal b: Box<integer> = { held = 3 }\n" ..
      "use(v, a, b.held == 4)",
    -- a name or a field that a test narrows to no text
    bound .. "local shown: integer | string = if v ~= nil then v else err end\nif shown is integer then use(shown == 4) end",
    "local record W\n  why: string | integer\nend\n" .. bound .. "local w: W = { why = err }\nlocal why = w.why\nif why is integer then use(v, why > 3) end",
    -- two literals of the same fields are two tables
    bound .. "local bad = { ok = false, text = err }\nlocal good = { ok = true, text = name() }\nuse(v, bad, good.text:sub(1, 1) == '#')",
    bound .. "local bad = { e = err }\nfor _, z in ipairs({ { e = 'q' } }) do use(v, bad, z.e == 'k') end",
    -- two records of one tagged union, in one name
    "local type Answer = {kind: 'text', body: string} | {kind: 'failed', body: string}\nlocal out: Answer = { kind = 'text', body = name() }\n" ..
      bound .. "if v == nil then out = { kind = 'failed', body = err } end\nif out.kind == 'text' then use(out.body:sub(1, 1)) end",
    "local record Box<T>\n  held: T\nend\nlocal enum E\n  'on'\n  'off'\nend\n" .. bound ..
      "local a: Box<string> = { held = err }\nlocal b: Box<E> = { held = 'on' }\nuse(v, a, b.held == 'on')",
    -- what it is compared with is no text
    "local record W\n  why: string | boolean\nend\n" .. bound .. "local w: W = { why = err }\nuse(v, w.why == false)",
    "local record W\n  why: string | integer\nend\n" .. bound .. "local w: W = { why = err }\nlocal function f(limit: integer?, either: integer | boolean)\n" ..
      "  use(w.why == limit, w.why == either)\nend\nuse(v, f)",
    -- a key that is written as the path of another
    bound .. "local m: mut {string: {string: string}} = {}\nm['a'] = { b = name() }\nlocal record R\n  a: {string: string}\n  ['a.b']: string\nend\n" ..
      "local r: R = { a = { b = name() }, ['a.b'] = err }\nuse(v, m, (r.a['b'] or '') == 'x')",
    -- a method of either record of a union
    "local record A\n  kind: 'a'\n  find: function(A, string): boolean\nend\nlocal record B\n  kind: 'b'\n  find: function(B, string): boolean\nend\n" ..
      bound .. "local function f(db: A | B)\n  use(v, db:find(err))\nend\nuse(f)",
    -- a method of a type parameter's bound, and of a local named as the library is
    "local interface D\n  find: function(D, string): boolean\nend\n" .. bound ..
      "local function f<T is D>(i: T)\n  use(i:find(err))\nend\nuse(v, f)",
    "local record S\n  find: function(string, string): boolean\nend\n" .. bound ..
      "local function f(string: S)\n  use(string.find(err, 'x'))\nend\nuse(v, f)",
  })
  breaches("a failure's reason", {
    -- a value that may be nil, or either record of a union, may be the record that holds it
    bound .. "local bad: {text: string}? = nil\nif v == nil then bad = { text = err } end\nif bad ~= nil then use(v, bad.text:find('x')) end",
    "local type Answer = {kind: 'text', body: string} | {kind: 'failed', body: string}\nlocal out: Answer = { kind = 'text', body = name() }\n" ..
      bound .. "if v == nil then out = { kind = 'failed', body = err } end\nuse(out.body:find('x'))",
    -- a value of an enum is a text
    "local enum E\n  'timeout'\n  'closed'\nend\nlocal want: E = 'timeout'\n" .. bound .. "use(v, err == want)",
  })
  breaches("bad.text: a failure's reason", {
    bound .. "local bad = { ok = false, text = err }\nuse(v, bad.text:sub(1, 1) == '#')",
  })
  breaches("shown: a failure's reason", {
    bound .. "local shown: integer | string = if v ~= nil then v else err end\nif shown is string then use(shown == 'x') end",
  })
  breaches("a.held: a failure's reason", {
    "local record Box<T>\n  held: T\nend\n" .. bound .. "local a: Box<string> = { held = err }\nuse(v, a.held == 'x')",
  })
end

local function test_a_reason_read_by_its_length_as_a_key_or_as_a_pattern_is_flagged()
  local read = "err: a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  local map = "local seen: mut {string: boolean} = {}\n"
  breaches(read, {
    bound .. "use(v, #err)", bound .. "use(v, #err > 80)", bound .. "use(v, 3 == #err:lower())",
    bound .. "use(v, err:len())", bound .. "use(v, string.len(err) > 80)", bound .. "use(v, #err > 1, 1 == #err)", bound .. "use(v, #err <= 1)",
    bound .. "use(v, string.gsub(err, 'x', '') == 'y')",
    map .. bound .. "use(v, seen[err])", map .. bound .. "seen[err] = true\nuse(v)",
    bound .. "local once: {string: boolean} = { [err] = true }\nuse(v, once)",
    bound .. "use(v, name():find(err))", bound .. "use(v, name():find(err, 1, true))", bound .. "use(v, string.match(name(), err))",
    bound .. "use(v, name():gsub(err, ''))", bound .. "for word in name():gmatch(err) do use(v, word) end",
    bound .. "local text, n = err:gsub('x', '')\nuse(v, text, n)", bound .. "local n = 0\nlocal text = ''\ntext, n = err:gsub('x', '')\nuse(v, text, n)",
    bound .. "use(v, select(2, err:gsub('x', '')))", bound .. "local text, n = string.gsub(err, 'x', '')\nuse(v, text, n)",
    bound .. "local text = err:gsub('x', '')\nuse(v)\nuse(text)\nuse((err:gsub('x', '')):find('y'))",
  })
  keeps({
    bound .. "use(v, #err == 0, 0 < #err, #err ~= 0, (#err) > 0, #err >= 1, #err < 1, 1 <= #err, 1 > #err, err:len() > 0)",
    bound .. "local text = ''\nlocal _: integer\ntext, _ = err:gsub('x', '')\nuse(v, text)",
    -- a method of a record is none of the library's
    "local record DB\n  find: function(DB, string): boolean\nend\nlocal db: DB = { find = function(_: DB, _s: string): boolean return true end }\n" ..
      bound .. "use(v, db:find(err))", bound .. "local text = err:gsub('x', '')\nuse(v, text)",
    bound .. "local text, _ = err:gsub('x', '')\nuse(v, text)", bound .. "local text, _n = err:gsub('x', '')\nuse(v, text)", bound .. "use(v, select(1, err:gsub('x', '')))",
    bound .. "use(v, name():gsub('x', err))", map .. bound .. "use(v, err, seen[name()], #name())",
  })
end

local function test_a_reason_read_by_a_string_function_kept_in_a_local_is_flagged()
  local read = "err: a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  breaches(read, {
    "local sf = string.find\n" .. bound .. "use(v, sf(err, 'x'))", "local sf <const> = string.find\nlocal again = sf\n" .. bound .. "use(v, again(err, 'x'))",
    "local lower = string.lower\n" .. bound .. "use(v, lower(err) == 'x')", bound .. "use(v, (string.lower)(err):find('y'))",
    "local sf = (string.find)\n" .. bound .. "use(v, sf(err, 'x'))",
    "local cut, find = string.sub, string.find\n" .. bound .. "use(v, cut(err, 1, 2), find)",
    "local sf = string.find\n" .. bound .. "use(v, sf(name(), err))",
  })
  keeps({
    "local sf = string.find\nsf = function(_: string, _p: string): integer return 1 end\n" .. bound .. "use(v, sf(err, 'x'))",
    "local sf = string.format\n" .. bound .. "use(v, sf('%s', err))",
    "local sf = string.find\n" .. bound .. "local function f(sf: function(string, string): string)\n  use(sf(err, 'x'))\nend\nuse(v, f, sf)",
  })
end

local function test_a_reason_is_followed_past_what_hands_it_on()
  local read = "a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  breaches(read, {
    bound .. "use(v, assert(err):find('x'))", bound .. "use(v, (err or ''):find('x'))", bound .. "use(v, (name() or err) == 'x')",
    bound .. "use((if v == nil then err else '' end):find('x'))", bound .. "use((if v == nil then '' else err end):find('x'))",
    bound .. "use((v == nil and err) == 'x')", bound .. "use(v, string.lower(err) == 'x')",
    bound .. "local why = err or name()\nuse(v, why:find('x'))",
  })
  keeps({ bound .. "use(v, (err == '' or name() == 'x'))", bound .. "use((if err == '' then name() else 'y' end):find('x'), v)" })
end

--- The corners of rules the first programs did not reach: each string method a reason is parsed with, a result that admits nil
--- as `any` does, every expression that cannot be nil, a callee whose last parameter is no string, and two problems on a line.
local function test_every_string_method_and_wrapper_a_reason_is_read_through_is_flagged()
  local read = "a failure's reason is read for what it says"
  local bound = "local v, err = get()\n"
  breaches(read, {
    bound .. "use(v, err:byte(1))", bound .. "use(v, err:gmatch('x'))", bound .. "use(v, err:upper():find('x'))",
    bound .. "use(v, err:sub(1, 2))", bound .. "use(v, string.sub(err, 1, 2))", bound .. "use(v, string.byte(err))",
  })
end

local function test_a_result_that_admits_nil_as_any_does_and_every_value_that_cannot_be_nil_are_judged()
  breaches("beside its reason", { "local function f(): any, string\n  return 1, 'x'\nend\nuse(f)" })
  local never = "the declared failure never happens"
  breaches(never, {
    "local function f(s: string): string?, string\n  return s .. 'x', ''\nend\nuse(f)",
    "local function f(n: integer): integer?, string\n  return -n, ''\nend\nuse(f)",
    "local function f(t: {string}): integer?, string\n  return #t, ''\nend\nuse(f)",
    "local function f(b: boolean): boolean?, string\n  return not b, ''\nend\nuse(f)",
    "local function f(n: integer): boolean?, string\n  return n < 2, ''\nend\nuse(f)",
    "local function f(): {string: string}?, string\n  local m: {string: string} = {}\n  return m, ''\nend\nuse(f)",
    "local function f(): {string}?, string\n  local a: {string} = {}\n  return a, ''\nend\nuse(f)",
    "local enum E\n  'a'\n  'b'\nend\nlocal function f(): E?, string\n  local e: E = 'a'\n  return e, ''\nend\nuse(f)",
    "local record R\n  n: integer\nend\nlocal function f(): R?, string\n  local r: R = { n = 1 }\n  return r, ''\nend\nuse(f)",
  })
  keeps({ "local function f(r: {string}?): {string}?, string\n  return r, ''\nend\nuse(f)" })
end

local function test_a_callee_whose_last_parameter_is_no_string_does_not_take_the_reason_and_two_problems_on_a_line_come_in_source_order()
  breaches("its error slot is dropped", { "local function other(_v: integer?, _why: any) end\nother(get())" })
  local found = problems_of("put() use(get())")
  assert(#found == 2 and found[1]:find(":1: put: ", 1, true) ~= nil and found[2]:find(":11: get: ", 1, true) ~= nil, table.concat(found, "\n"))
end

--- The modules a program that answers a [`cosmic.failure`] record reads.
local FAILURE_MODULES <const>: {string: string} = {
  ["cosmic.log"] = Fixture.LOG,
  ["cosmic.failure"] = "local class Failure\n  message: string\nend\nreturn Failure\n",
}

--- A function that answers its value alone or a failure, as the new grammar's convention writes it.
local UNION <const> = table.concat({
  "local Failure = require('cosmic.failure')",
  "local function f(n: integer): (integer) | (nil, Failure)",
  "  if n > 0 then return n end",
  "  local e: Failure = { message = 'no' }",
  "  return nil, e",
  "end",
  "",
}, "\n")

local function test_a_call_of_a_function_that_answers_a_failure_record_is_held_to_rule_1()
  local ignored = problems_of(UNION .. "f(1)\n", nil, FAILURE_MODULES)
  assert(#ignored == 1 and ignored[1]:find("f: its failure is ignored", 1, true) ~= nil, table.concat(ignored, "\n"))
  -- a value read alone is `integer?`, which the checker holds the caller to test
  local tested = problems_of(UNION .. "local v = f(1)\nif v ~= nil then use(v) end\n", nil, FAILURE_MODULES)
  assert(#tested == 0, table.concat(tested, "\n"))
  local kept = problems_of(UNION .. "local v, e = f(1)\nuse(v)\nuse(e)\nuse(assert(f(2)))\nuse(f(3)!)\n", nil,
    FAILURE_MODULES)
  assert(#kept == 0, table.concat(kept, "\n"))
end

local function test_a_function_that_declares_a_failure_record_and_never_fails_is_refused()
  local never = "local Failure = require('cosmic.failure')\n" ..
    "local function g(n: integer): (integer) | (nil, Failure)\n  return n + 1\nend\nlocal v, e = g(1)\nuse(v)\nuse(e)\n"
  local found = problems_of(never, nil, FAILURE_MODULES)
  assert(#found == 1 and found[1]:find("g: every return answers a value, so the declared failure never happens", 1, true) ~=
      nil, table.concat(found, "\n"))
  assert(#problems_of(never, exempting("exempt", { "x.tl:g" }), FAILURE_MODULES) == 0)
end

local function test_a_union_with_no_failure_record_is_read_by_no_rule()
  local other = "local function h(n: integer): (true, integer) | (false, string)\n" ..
    "  if n > 0 then return true, n end\n  return false, 'no'\nend\nh(1)\n"
  local found = problems_of(other, nil, FAILURE_MODULES)
  assert(#found == 0, table.concat(found, "\n"))
end

local function test_an_effect_that_answers_a_failure_record_is_held_to_its_slot()
  local effect = "local Failure = require('cosmic.failure')\n" ..
    "local function put(n: integer): (true) | (false, Failure)\n  if n > 0 then return true end\n" ..
    "  local e: Failure = { message = 'no' }\n  return false, e\nend\n"
  local dropped = problems_of(effect .. "local done = put(1)\nuse(done)\n", nil, FAILURE_MODULES)
  assert(#dropped == 1 and dropped[1]:find("put: its error slot is dropped", 1, true) ~= nil, table.concat(dropped, "\n"))
  local ignored = problems_of(effect .. "put(1)\n", nil, FAILURE_MODULES)
  assert(#ignored == 1 and ignored[1]:find("put: its failure is ignored", 1, true) ~= nil, table.concat(ignored, "\n"))
  local always = "local Failure = require('cosmic.failure')\n" ..
    "local function put(n: integer): (true) | (false, Failure)\n  use(n)\n  return true\nend\nlocal _, _ = put(1)\n"
  local never = problems_of(always, nil, FAILURE_MODULES)
  assert(#never == 1 and never[1]:find("put: every return answers a value", 1, true) ~= nil, table.concat(never, "\n"))
end

local function test_a_failure_record_is_read_with_its_lists_in_either_order()
  local reversed = "local Failure = require('cosmic.failure')\n" ..
    "local function f(n: integer): (nil, Failure) | (integer)\n  if n > 0 then return n end\n" ..
    "  local e: Failure = { message = 'no' }\n  return nil, e\nend\nf(1)\n"
  local found = problems_of(reversed, nil, FAILURE_MODULES)
  assert(#found == 1 and found[1]:find("f: its failure is ignored", 1, true) ~= nil, table.concat(found, "\n"))
end

--- Functions whose failure stands beside lists of other shapes, or has a value after its record.
local BESIDE <const> = UNION .. table.concat({
  "local function h(n: integer): (integer, string) | (nil, Failure)",
  "  if n > 0 then return n, 'x' end",
  "  local _, e = f(n)",
  "  return nil, assert(e)",
  "end",
  "local function send(n: integer): (true) | (false) | (nil, Failure)",
  "  if n > 1 then return true elseif n > 0 then return false end",
  "  local _, e = f(n)",
  "  return nil, assert(e)",
  "end",
  "local function again(n: integer): (integer) | (nil, Failure, boolean)",
  "  if n > 0 then return n end",
  "  local _, e = f(n)",
  "  return nil, assert(e), true",
  "end",
  "local function both(n: integer): (true) | (false, Failure) | (nil, Failure)",
  "  if n > 0 then return true end",
  "  local _, e = f(n)",
  "  return nil, assert(e)",
  "end",
  "local function effect(n: integer): (true, integer) | (false, Failure)",
  "  if n > 0 then return true, n end",
  "  local _, e = f(n)",
  "  return false, assert(e)",
  "end",
  "",
}, "\n")

local function test_a_failure_beside_lists_of_any_shape_is_held_to_rule_1()
  for body, wanted in pairs({
      ["h(1)"] = "h: its failure is ignored", ["send(1)"] = "send: its failure is ignored",
      ["effect(1)"] = "effect: its failure is ignored",
      ["use(h(1))"] = "h: its failure is never read", ["use(h(1) or 0)"] = "h: its failure is never read",
      ["use(again(1) or 0)"] = "again: its failure is never read", ["again(1)"] = "again: its failure is ignored",
      ["use(send(1))"] = "send: its failure is never read", ["both(1)"] = "both: its failure is ignored",
      ["local done = both(1)\nuse(done)"] = "both: its error slot is dropped",
      ["local function two(_a: any, _b: any) end\ntwo((h(1)), 2)"] = "h: its failure is never read",
  }) do
    local said = problems_of(BESIDE .. body .. "\n", nil, FAILURE_MODULES)
    assert(#said == 1 and said[1]:find(wanted, 1, true) ~= nil, body .. ": " .. table.concat(said, "\n"))
  end
  for _, body in ipairs({
      "local n, s = h(1)\nuse(n, s)", "local n = h(1)\nif n ~= nil then use(n) end", "local ok, e = send(1)\nuse(ok, e)",
      "local ok, n = effect(1)\nuse(ok, n)",
      -- the second parameter takes the failure, and a repeated record is no failure's list
      "local function two(_a: any, _b: any) end\ntwo(h(1))",
      "local function g(n: integer): (integer) | (nil, Failure...)\n  return n + 1\nend\nuse(g(1) or 0)",
      "use(assert(h(1)))", "local _, _ = h(1)",
      "local function on(n: integer): (integer, string) | (nil, Failure) return h(n) end\nuse(on)",
  }) do
    local said = problems_of(BESIDE .. body .. "\n", nil, FAILURE_MODULES)
    assert(#said == 0, body .. ": " .. table.concat(said, "\n"))
  end
end

local function test_a_failure_beside_lists_of_any_shape_that_never_happens_is_refused()
  local never = "g: every return answers a value, so the declared failure never happens"
  for _, body in ipairs({
      "local function g(n: integer): (integer, string) | (nil, Failure)\n  return n, 'x'\nend\nuse(g)",
      "local function g(n: integer): (true) | (false) | (nil, Failure)\n  if n > 0 then return true end\n  return false\nend\nuse(g)",
      "local function g(n: integer): (true, integer) | (false, Failure)\n  return true, n\nend\nuse(g)",
      "local function g(n: integer): (integer) | (nil, Failure, boolean)\n  return n + 1\nend\nuse(g)",
      "local function g(n: integer): (true, integer) | (false, Failure)\n  local yes: true = true\n  return yes, n\nend\nuse(g)",
  }) do
    local said = problems_of(BESIDE .. body .. "\n", nil, FAILURE_MODULES)
    assert(#said == 1 and said[1]:find(never, 1, true) ~= nil, body .. ": " .. table.concat(said, "\n"))
  end
  for _, body in ipairs({
      -- a `false` beside a second value is the failure, spelled out or not
      "local function g(e: Failure): (true, integer) | (false, Failure)\n  return false, e\nend\nuse(g)",
      "local function g(n: integer, e: Failure): (true) | (nil, Failure) | (false, Failure)\n  if n > 0 then return true end\n" ..
        "  return false, e\nend\nuse(g)",
      "local function g(n: integer, e: Failure): (true) | (false, Failure) | (nil, Failure)\n  if n > 0 then return true end\n" ..
        "  return nil, e\nend\nuse(g)",
      "local function g(n: integer, e: Failure): (true) | (false, Failure) | (nil, Failure)\n  if n > 0 then return true end\n" ..
        "  return false, e\nend\nuse(g)",
      "local function g(e: Failure, done: boolean): (boolean, integer) | (false, Failure)\n  return done, e\nend\nuse(g)",
      "local function g(n: integer): (true) | (false, Failure...)\n  if n > 0 then return true end\n  return false\nend\nuse(g)",
      "local function g(e: Failure, no: false): (true, integer) | (false, Failure)\n  return no, e\nend\nuse(g)",
  }) do
    local said = problems_of(BESIDE .. body .. "\n", nil, FAILURE_MODULES)
    assert(#said == 0, body .. ": " .. table.concat(said, "\n"))
  end
end

--- A record and a class with functions that may fail, called on a value: `o:from_field()`, `r:from_statement()`,
--- `c:from_body()` and `c:from_class_statement()`, each declared in another of the forms the grammar has.
local METHODS <const> = UNION .. table.concat({
  "local record O",
  "  from_field: function(O, integer): (integer) | (nil, Failure)",
  "end",
  "local o: O = { from_field = function(_: O, n: integer): (integer) | (nil, Failure) return f(n) end }",
  "local record R",
  "  n: integer",
  "end",
  "function R.from_statement(self: R): (integer) | (nil, Failure)",
  "  return f(self.n)",
  "end",
  "local r: R = { n = 1 }",
  "local class C",
  "  n: integer",
  "  function from_body(self): (integer) | (nil, Failure)",
  "    return f(self.n)",
  "  end",
  "end",
  "function C.from_class_statement(self: C): (integer) | (nil, Failure)",
  "  return f(self.n)",
  "end",
  "local c: C = { n = 1 }",
  "",
}, "\n")

--- What the checks say of `body` after `before`, a program of the failure records.
local function after(before: string, body: string): {string}
  return problems_of(before .. body, nil, FAILURE_MODULES)
end

local function test_a_method_call_is_held_to_rule_1_however_the_method_is_declared()
  for call, name in pairs({
      ["o:from_field(1)"] = "o:from_field", ["r:from_statement()"] = "r:from_statement", ["R.from_statement(r)"] = "R.from_statement",
      ["c:from_body()"] = "c:from_body", ["c:from_class_statement()"] = "c:from_class_statement",
  }) do
    local said = after(METHODS, call .. "\n")
    assert(#said == 1 and said[1]:find(name .. ": its failure is ignored", 1, true) ~= nil, call .. ": " .. table.concat(said, "\n"))
    local bound = after(METHODS, "local v, e = " .. call .. "\nuse(v, e)\n")
    assert(#bound == 0, call .. ": " .. table.concat(bound, "\n"))
  end
  -- a function that returns `T?, string` is held alike
  local tuple = "local class C\n  n: integer\n  function get(self): integer?, string\n    if self.n > 0 then return self.n, '' end\n" ..
    "    return nil, 'no'\n  end\nend\nlocal c: C = { n = 1 }\n"
  breaches("c:get: its failure is ignored", { tuple .. "c:get()" })
end

local function test_a_failure_that_no_test_reads_is_refused_where_a_value_is_handed_on()
  local any = "takes `any`, so nothing tests the value for nil"
  local other = "`or` drops it and goes on with what is on its right"
  for body, wanted in pairs({
      ["use(f(1))"] = any, ["use((f(1)))"] = any, ["use(f(1), 2)"] = any, ["use(1, f(1))"] = any, ["print(tostring(f(1)))"] = any,
      ["local function one(_v: any) end\none(f(1))"] = any, ["l:note(f(1))"] = any, ["use(o:from_field(1))"] = any,
      ["use(f(1) or 0)"] = other, ["local v = f(1) or 0\nuse(v)"] = other, ["local v = (f(1)) or 0\nuse(v)"] = other,
      ["local v = c:from_body() or f(2)\nuse(v)"] = other,
      -- past an `if` expression, and the right of an `and` or an `or`
      ["use((f(1) or 0) == 1)"] = other, ["use(-(f(1) or 0))"] = other, ["if (f(1) or 0) == 1 then use(1) end"] = other,
      ["use(if c.n > 0 then f(1) or 0 else 2 end)"] = other,
      -- the failure lands in no second parameter
      ["local function both(_v: any, _why?: Failure) end\nboth((f(1)))"] = any,
      ["local function both(_v: any, _why?: Failure) end\nboth(f(1), nil)"] = any,
      ["use(if c.n > 0 then f(1) else 0 end)"] = any, ["use(c.n > 0 and f(1))"] = any,
      ["local v = (if c.n > 0 then f(1) else nil end) or 0\nuse(v)"] = other, ["local m: integer? = nil\nlocal v = m or f(1) or 0\nuse(v)"] = other,
  }) do
    local notes = "local record L\n  note: function(L, any)\nend\nlocal l: L = { note = function(_: L, _v: any) end }\n"
    local said = after(METHODS .. notes, body .. "\n")
    assert(#said == 1 and said[1]:find("its failure is never read", 1, true) ~= nil and said[1]:find(wanted, 1, true) ~= nil,
      body .. ": " .. table.concat(said, "\n"))
  end
  -- the checker holds a value typed `T?` to a test, a name bound beside it says that the failure is dropped on purpose, and a
  -- parameter after the value takes the failure
  for _, body in ipairs({
      "local v = f(1)\nif v ~= nil then use(v) end", "local v, _ = f(1)\nuse(v or 0)", "if f(1) == 1 then use(1) end",
      "local function took(_v: integer?) end\ntook(f(1))", "local function both(_v: any, _why?: Failure) end\nboth(f(1))",
      "local v = 0 or f(1)\nuse(v)", "use(assert(f(1)))", "use(f(1)! or 0)",
      -- a condition tests the nil
      "if f(1) or f(2) then use(1) end", "while (f(1) or f(2)) and c.n > 0 do use(1) end", "use(not (f(1) or f(2)))",
      "use(if f(1) or f(2) then 1 else 2 end)", "repeat use(1) until f(1) or f(2)",
      "use((f(1) or f(2)) ~= nil)", "use(nil == (f(1) or f(2)))", "use((f(1) or f(2)) is integer)", "use((f(1) or f(2)) and 3)",
      "if (if c.n > 0 then f(1) or f(2) else nil end) then use(1) end", "if (f(1) or f(2)) or c.n > 0 then use(1) end",
  }) do
    local said = after(METHODS, body .. "\n")
    assert(#said == 0, body .. ": " .. table.concat(said, "\n"))
  end
end

local function test_a_function_that_never_fails_is_let_off_only_where_a_slot_declares_the_failure()
  local never = "every return answers a value, so the declared failure never happens"
  local get = "function get(self): (integer) | (nil, Failure)\n    return self.n + 1\n  end\n"
  for name, body in pairs({
      ["C:get"] = "local class C\n  n: integer\n  " .. get .. "end\nlocal _: C = { n = 1 }\n",
      ["D.get"] = "local record D\n  n: integer\nend\nfunction D.get(self: D): (integer) | (nil, Failure)\n  return self.n + 1\nend\n" ..
        "local _: D = { n = 1 }\n",
      -- the `D` that lists the interface is another
      ["D.get "] = "local interface Source\n  n: integer\n  get: function(Source): (integer) | (nil, Failure)\nend\n" ..
        "local function z()\n  local class D is Source\n    n: integer\n  " .. get .. "  end\n  local _: D = { n = 1 }\nend\nuse(z)\n" ..
        "local record D\n  n: integer\nend\nfunction D.get(self: D): (integer) | (nil, Failure)\n  return self.n + 1\nend\n" ..
        "local _: D = { n = 1 }\n",
      ["a function literal "] = "local g = (function(): (integer) | (nil, Failure) return 1 end)\nlocal v, e = g()\nuse(v, e)\n",
      ["a function literal  "] = "local g = { get = function(): (integer) | (nil, Failure) return 1 end }\nlocal v, e = g.get()\nuse(v, e)\n",
      ["a function literal   "] = "use(function(): (integer) | (nil, Failure) return 1 end)\n",
      ["a function literal    "] = "local v, e = (function(): (integer) | (nil, Failure) return 1 end)()\nuse(v, e)\n",
      ["a function literal"] = "local g = function(): (integer) | (nil, Failure) return 1 end\nlocal v, e = g()\nuse(v, e)\n",
  }) do
    local said = after(UNION, body)
    assert(#said == 1 and said[1]:find(name:gsub(" +$", "") .. ": " .. never, 1, true) ~= nil, name .. ": " .. table.concat(said, "\n"))
  end
  local source = "local interface Source\n  n: integer\n  get: function(Source): (integer) | (nil, Failure)\nend\n"
  for _, body in ipairs({
      source .. "local class C is Source\n  n: integer\n  " .. get .. "end\nlocal _: C = { n = 1 }\n",
      -- an interface that the listed one lists declares it
      source .. "local interface Wide is Source\n  m: integer\nend\nlocal class C is Wide\n  n: integer\n  m: integer\n  " .. get ..
        "end\nlocal _: C = { n = 1, m = 2 }\n",
      source .. "local record D is Source\n  n: integer\n  get: function(D): (integer) | (nil, Failure)\nend\n" ..
        "function D.get(self: D): (integer) | (nil, Failure)\n  return self.n + 1\nend\nlocal _: D = { n = 1, get = D.get }\n",
      "local g: function(): (integer) | (nil, Failure) = function(): (integer) | (nil, Failure) return 1 end\nlocal v, e = g()\nuse(v, e)\n",
      -- the field of the value's type declares it
      "local record O\n  get: function(O): (integer) | (nil, Failure)\nend\n" ..
        "local o: O = { get = function(_: O): (integer) | (nil, Failure) return 1 end }\n" ..
        "function o.get(_: O): (integer) | (nil, Failure)\n  return 2\nend\n",
      "local record O\n  get: function(O): (integer) | (nil, Failure)\nend\n" ..
        "local _: O = { get = function(_: O): (integer) | (nil, Failure) return 1 end }\n",
  }) do
    local said = after(UNION, body)
    assert(#said == 0, body .. ": " .. table.concat(said, "\n"))
  end
end
