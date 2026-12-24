--- Tests of [`internal.build.syntax_analyzer`] and [`internal.build.syntax_link_text`]: what each reads of a source, and what the new grammar
--- changes of the analysis the fork made once, which is what these tests say.
local Analyzer = require("internal.build.syntax_analyzer")
local Node = require("internal.build.syntax_node")
local SyntaxLinkText = require("internal.build.syntax_link_text")
local Fs = require("cosmic.fs")
local Template = require("cosmic.template")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

Test.policy{ grants = { { path = "cosmic/csv.tl", letters = "r" } } }

--- Joins lines the way a real source file would read.
local function lines(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The analysis of `source`, a file named `name`.
local function analyzed(source: string, name?: string): Analyzer.Analysis
  local found, why = Analyzer.analyze(source, name or "fixture.tl")
  return (assert(found, why))
end

--- One source and the rows of the analysis it exists for.
local record Fixture
  name: string
  dimension: string
  source: string
end

local FIXTURES: {Fixture} = {
  { name = "tests are the top-level local functions named test_", dimension = "analyzer tests", source = lines(
    "local function test_one() end",
    "local function helper() end",
    "local function test_two()",
    "  local function test_nested() end",
    "end") },
  { name = "a return of a name, a table and a call", dimension = "analyzer export", source = lines(
    "local M = {}",
    "return M") },
  { name = "a catalog holds literal failures and not those of an inner function", dimension = "analyzer catalog",
    source = lines(
      "local function refuse(why: string): nil, string return nil, why end",
      "--- Opens.",
      "local function open(path: string): boolean, string",
      "  if path == \"\" then",
      "    return nil, \"the path is empty\"",
      "  end",
      "  local function inner(): nil, string",
      "    return nil, \"an inner failure\"",
      "  end",
      "  if path == \"x\" then return false, \"that name is taken: \" .. path end",
      "  if path == \"y\" then return nil, \"no\" end",
      "  return refuse(\"it was refused here\")",
      "end",
      "return open") },
  { name = "a record, its fields and an enum", dimension = "analyzer docs", source = lines(
    "--- A module.",
    "",
    "--- A shape.",
    "local record Shape",
    "  --- The width.",
    "  width: integer",
    "  height: integer -- trailing note",
    "  --- How it is drawn.",
    "  enum Style",
    "    --- Plain.",
    "    \"plain\"",
    "    \"fancy\"",
    "  end",
    "  record Corner",
    "    x: integer",
    "  end",
    "  area: function(self: Shape,",
    "    scale: integer): integer",
    "end",
    "",
    "--- Draws.",
    "function Shape.draw(self: Shape, style: Shape.Style): boolean",
    "  return true",
    "end",
    "",
    "local type Alias = {string: integer}",
    "--- A value.",
    "local LIMIT <const> = 3",
    "return Shape") },
  { name = "a module returns a variable typed as a record", dimension = "analyzer docs", source = lines(
    "local record Thing",
    "  n: integer",
    "end",
    "local record Hidden",
    "  m: integer",
    "end",
    "--- Makes one.",
    "local function make(h: Hidden): Thing return {} end",
    "local api: Thing = { n = 1 }",
    "function api.make(h: Hidden): Thing return make(h) end",
    "return api") },
  { name = "a function the record's field is implemented by", dimension = "analyzer docs", source = lines(
    "local record Api",
    "  --- The declared field.",
    "  make: function(): integer",
    "end",
    "--- The implementation.",
    "function Api.make(): integer",
    "  return 1",
    "end",
    "return Api") },
  { name = "a record only the returned variable's type names", dimension = "analyzer docs", source = lines(
    "local record Thing",
    "  --- The count.",
    "  n: integer",
    "end",
    "local api: Thing = { n = 1 }",
    "return api") },
  { name = "a long string message starts with its line break", dimension = "analyzer catalog", source = lines(
    "local function open(path: string): nil, string",
    "  return nil, [[",
    "the path is empty]]",
    "end",
    "return open") },
  { name = "a table return gives its members their names", dimension = "analyzer docs", source = lines(
    "--- Adds.",
    "local function add(a: integer, b: integer): integer return a + b end",
    "local function sub(a: integer, b: integer): integer return a - b end",
    "return { plus = add, [\"minus\"] = sub }") },
  { name = "references follow the alias in scope and stop at its reassignment", dimension = "analyzer references",
    source = lines(
      "local Fs = require(\"cosmic.fs\")",
      "local function a()",
      "  local Fs = require(\"cosmic.json\")",
      "  return Fs.encode",
      "end",
      "local first = Fs.read",
      "Fs.write = nil",
      "for i = 1, 2 do local Fs = i end",
      "return require(\"cosmic.string\").trim") },
  { name = "a name bound once to a module is bound", dimension = "analyzer bound", source = lines(
    "local Fs = require(\"cosmic.fs\")",
    "local type Json = require(\"cosmic.json\")",
    "local Twice = require(\"cosmic.a\")",
    "Twice = require(\"cosmic.b\")",
    "local Two = require(\"cosmic.c\")",
    "local Two = require(\"cosmic.d\")",
    "local Typed: any = require(\"cosmic.e\")",
    "return Fs") },
  { name = "an example carries what it uses and no more", dimension = "analyzer examples", source = lines(
    "local Fs = require(\"cosmic.fs\")",
    "local Json = require(\"cosmic.json\")",
    "local Test = require(\"cosmic.test\")",
    "",
    "Test.policy{}",
    "",
    "local function inner(): integer",
    "  return 1",
    "end",
    "",
    "--- Helps the example.",
    "local function helper(): integer",
    "  return inner() + 1",
    "end",
    "",
    "local record Pair",
    "  a: integer",
    "end",
    "",
    "--- Reads.",
    "function Example.read()",
    "  local p: Pair = { a = helper() }",
    "  assert(Fs.read(\"x\") == nil and p.a == 2)",
    "end",
    "",
    "-- a note on what follows",
    "function Example.shadowed(helper: integer)",
    "  local Fs = 1",
    "  assert(helper == Fs)",
    "end") },
  { name = "a policy is read as data", dimension = "analyzer inputs", source = lines(
    "local Test = require(\"cosmic.test\")",
    "",
    "Test.policy{",
    "  grants = { { path = \"testdata\", letters = \"r\" }, { path = \"/cache/zig\", letters = \"rwxc\" },",
    "    { calls = \"nest\" } },",
    "  loopback = { \"127.0.0.1\" }, env = { \"HOME\" }, profiles = { \"system\" },",
    "  [\"requires\"] = { \"proc\" },",
    "}",
    "local function test_it() end") },
  { name = "links in comments resolve against what the file declares and requires", dimension = "link_text",
    source = lines(
      "local Fs = require(\"cosmic.fs\")",
      "--- A shape: see [`Shape.width`], [`Fs.read`], [`helper`] and [the guide](doc/a.md).",
      "local record Shape",
      "  width: integer",
      "end",
      "",
      "-- [`helper`] is not in scope above its declaration, [`Shape.draw`] is declared below.",
      "local function helper()",
      "  local Fs = 1",
      "  -- [`Fs.read`] is shadowed here.",
      "end",
      "function Shape.draw() end",
      "return Shape") },
}

local function test_a_fixture_is_analyzed_with_the_rows_it_exists_for()
  for _, case in ipairs(FIXTURES) do
    local found, why = Analyzer.analyze(case.source, "fixture.tl")
    assert(found ~= nil, case.name .. ": " .. tostring(why))
    local rows: integer
    if case.dimension == "analyzer tests" then
      rows = #found.tests
    elseif case.dimension == "analyzer export" then
      rows = #found.export
    elseif case.dimension == "analyzer catalog" then
      rows = #found.catalog
    elseif case.dimension == "analyzer docs" then
      rows = #found.docs
    elseif case.dimension == "analyzer references" then
      rows = #found.references
    elseif case.dimension == "analyzer bound" then
      rows = #found.bound
    elseif case.dimension == "analyzer examples" then
      rows = #found.examples
    elseif case.dimension == "analyzer inputs" then
      rows = if found.inputs ~= nil then 1 else 0 end
    elseif case.dimension == "link_text" then
      local chunk = assert(Node.parse(case.source, "fixture.tl"))
      rows = #SyntaxLinkText.found(chunk, Node.scope(chunk, "fixture.tl"), case.source)
    else
      error("unknown dimension " .. case.dimension)
    end
    assert(rows > 0, case.name .. ": no " .. case.dimension .. " rows")
  end
end

--- A line ends at `\r`, `\r\n` and `\n\r` as at `\n`: a text of three lines with no `\n` in it is analyzed, and what
--- it exports is documented from the comment on the line above it.
local function test_a_line_ends_at_each_of_the_lexers_line_breaks()
  for _, ending in ipairs({ "\r", "\r\n", "\n\r", "\n" }) do
    local source = table.concat({ "local x = 1", "--- Counts.", "local record counter", "end", "return counter", "" }, ending)
    local found, why = Analyzer.analyze(source, "counter.tl")
    assert(found ~= nil, ("%q: %s"):format(ending, tostring(why)))
    assert(#found.docs > 0, ("%q: no docs"):format(ending))
  end
end

local function test_a_policy_the_build_cannot_read_is_refused()
  local record Refused
    what: string
    source: string
  end
  local cases: {Refused} = {
    { what = "a policy twice",
      source = lines('local Test = require("cosmic.test")', "Test.policy{}", "Test.policy{}") },
    { what = "an unknown field",
      source = lines('local Test = require("cosmic.test")', "Test.policy{ nothing = true }") },
    { what = "a policy in a function",
      source = lines('local Test = require("cosmic.test")', "local function f() Test.policy{} end") },
    { what = "a policy that is a value",
      source = lines('local Test = require("cosmic.test")', "local p = {}", "Test.policy(p)") },
    {
      what = "a path that climbs",
      source = lines('local Test = require("cosmic.test")',
        'Test.policy{ grants = { { path = "../x", letters = "r" } } }'),
    },
    {
      what = "an escape in a path",
      source = lines('local Test = require("cosmic.test")',
        'Test.policy{ grants = { { path = "a\\tb", letters = "r" } } }'),
    },
    { what = "a loopback that is not",
      source = lines('local Test = require("cosmic.test")', 'Test.policy{ loopback = { "10.0.0.1" } }') },
  }
  for _, case in ipairs(cases) do
    local _, why = Analyzer.analyze(case.source, "fixture_test.tl")
    assert(why:find("fixture_test.tl:", 1, true) == 1 and why:find(": test.policy: ", 1, true) ~= nil, case.what .. ": " .. why)
  end
end

--- A deliberate difference: a source cannot jump, so a policy is never refused for a jump past its call.
local function test_a_goto_is_a_parse_error_and_no_refusal_of_the_policy()
  local source = lines('local Test = require("cosmic.test")', "Test.policy{}", "goto done", "::done::")
  local found, why = Analyzer.analyze(source, "fixture_test.tl")
  assert(found == nil and why:find("goto", 1, true) ~= nil, tostring(why))
end

--- A deliberate difference: a method is a member of its class, with `self`, and its doc comment is the one above it.
local function test_a_classs_methods_are_documented_as_the_methods_the_fork_documented()
  local found = analyzed(lines(
    "--- A stream.",
    "local class Stream",
    "  __close: function(self: Stream)",
    "  --- The count.",
    "  n: integer",
    "",
    "  --- Reads.",
    "  function read(self, max: integer?): string?, string",
    "    return nil, \"nothing to read\"",
    "  end",
    "end",
    "",
    "return Stream"))
  local by: mut {string: Analyzer.DocEntry} = {}
  for _, entry in ipairs(found.docs) do
    by[entry.source_symbol] = entry
  end
  local stream = assert(by["Stream"], "a class is documented")
  assert(stream.kind == "record" and stream.exported, "a class is documented as a record")
  local count = assert(by["Stream.n"], "a field is documented")
  assert(count.kind == "field" and count.text == "The count.")
  local close = assert(by["Stream.__close"], "a metamethod is documented")
  assert(close.kind == "metamethod" and close.signature == "__close: function(self: Stream)")
  local read = by["Stream:read"]
  assert(read ~= nil and read.kind == "method" and read.symbol == "read" and read.exported and read.text == "Reads.")
  assert(read.signature == "function read(self, max: integer?): string?, string", read.signature)
  -- The metamethods follow the fields, and the methods come last, as the docs list them.
  local order: mut {string} = {}
  for _, entry in ipairs(found.docs) do
    order[#order + 1] = entry.source_symbol
  end
  assert(table.concat(order, " ") == " Stream Stream.n Stream.__close Stream:read", table.concat(order, " "))
  assert(#found.catalog == 1 and found.catalog[1].symbol == "Stream:read" and found.catalog[1].message == "nothing to read")
end

--- A message is read as the source means it: an escape is decoded, and a long string's first line break is not its text.
local function test_a_catalog_message_is_read_as_the_source_means_it()
  local found = analyzed(lines(
    "local function f(): nil, string",
    "  return nil, \"say \\\"stop\\\" here\"",
    "end",
    "local function g(): nil, string",
    "  return nil, [[a long message]]",
    "end",
    "local function h(): nil, string",
    "  return nil, [[",
    "the first line break is the string's own]]",
    "end"))
  assert(#found.catalog == 3, tostring(#found.catalog))
  assert(support.nth(found.catalog, 1).message == 'say "stop" here', support.nth(found.catalog, 1).message)
  assert(support.nth(found.catalog, 2).message == "a long message", support.nth(found.catalog, 2).message)
  -- The line break that opens a long string is the string's own, not part of its value.
  assert(support.nth(found.catalog, 3).message == "the first line break is the string's own", support.nth(found.catalog, 3).message)
end

--- A failure built by [`cosmic.failure`] is cataloged by its message, one wrapped by [`Failure.within`] by its context,
--- and a [`Failure.system`] by the message it is given: the words a program prints for it. Another call contributes
--- nothing, and neither does a [`Failure.system`] given no message (the errno's words). A [`Failure.of_errno`] is
--- cataloged by the words after its errno.
local function test_a_catalog_message_is_read_through_a_failure_constructor()
  local found = analyzed(lines(
    "local function f(): nil, Failure",
    "  return nil, Failure.new(\"store: the key is \" .. key)",
    "end",
    "local function g(why: Failure): nil, Failure",
    "  return nil, Failure.within(why, \"sessions: store\")",
    "end",
    "local function h(): nil, Failure",
    "  return nil, made(\"not cataloged here\")",
    "end",
    "local function s(errno: integer, trouble: string): nil, Failure",
    "  return nil, Failure.system(errno, nil, \"child: start: \" .. trouble)",
    "end",
    "local function e(errno: integer): nil, Failure",
    "  return nil, Failure.system(errno)",
    "end",
    "local function o(errno: integer, path: string): nil, Failure",
    "  return nil, Failure.of_errno(errno, \"the lock is held\", path)",
    "end"))
  assert(#found.catalog == 4, tostring(#found.catalog))
  assert(support.nth(found.catalog, 4).message == "the lock is held", support.nth(found.catalog, 4).message)
  assert(support.nth(found.catalog, 1).message == "store: the key is \1", support.nth(found.catalog, 1).message)
  assert(support.nth(found.catalog, 2).message == "sessions: store", support.nth(found.catalog, 2).message)
  assert(support.nth(found.catalog, 3).message == "child: start: \1", support.nth(found.catalog, 3).message)
end

--- A message built by `("..."):format(...)` is cataloged as its format with a byte 1 for each directive, `%%` read as the `%` it
--- writes, whether it stands alone, in a constructor or in a `refuse`; a `refuse` that makes the Failure of a
--- `return nil, refuse(...)` is read as one that returns both, and `why or Failure.new(...)` as the Failure it makes.
local function test_a_catalog_message_is_read_through_a_format_and_a_refuse()
  local found = analyzed(lines(
    "local function f(): nil, Failure",
    "  return nil, Failure.new((\"key: %s holds %-3d of 100%% sure \" .. \"bytes at %5.2f\"):format(a, b, c))",
    "end",
    "local function g(): nil, Failure",
    "  return nil, refuse(at, where .. \" is not an array\")",
    "end",
    "local function h(): nil, Failure",
    "  return refuse((\"%s text ends early\"):format(name), path)",
    "end",
    "local function k(): nil, Failure",
    "  return nil, why or Failure.new(\"the count gave no row\")",
    "end",
    -- the argument with the most text is the message, wherever it stands
    "local function m(): nil, Failure",
    "  return nil, refuse(\"header\", \"the entry is cut short\", \"the path\")",
    "end"))
  assert(#found.catalog == 5, tostring(#found.catalog))
  assert(support.nth(found.catalog, 5).message == "the entry is cut short", support.nth(found.catalog, 5).message)
  assert(support.nth(found.catalog, 4).message == "the count gave no row", support.nth(found.catalog, 4).message)
  assert(support.nth(found.catalog, 1).message == "key: \1 holds \1 of 100% sure bytes at \1", support.nth(found.catalog, 1).message)
  assert(support.nth(found.catalog, 2).message == "\1 is not an array", support.nth(found.catalog, 2).message)
  assert(support.nth(found.catalog, 3).message == "\1 text ends early", support.nth(found.catalog, 3).message)
end

--- A message that a `local function` of the module builds, nested or not, is cataloged as the one value it returns, through
--- one such function alone. One of two returns, one assigned after and a name of none contribute nothing.
local function test_a_catalog_message_is_read_through_a_function_that_builds_it()
  local found = analyzed(lines(
    "local function shown(at: string): string return \"the shown \" .. at end",
    "local function again(at: string): string return \"over again \" .. again(at) end",
    "local function either(at: string): string",
    "  if at == \"\" then return \"this one is empty\" end",
    "  return \"another one\"",
    "end",
    "local function changed(at: string): string return \"the first words\" end",
    "changed = other",
    "local function f(at: string): nil, Failure",
    "  local function unknown(word: string): string",
    "    return \"no such option: \" .. word",
    "  end",
    "  if at == \"a\" then return nil, Failure.new(unknown(at)) end",
    "  if at == \"b\" then return nil, \"in: \" .. shown(at) end",
    "  if at == \"c\" then return nil, again(at) end",
    "  if at == \"d\" then return nil, either(at) end",
    "  if at == \"e\" then return nil, changed(at) end",
    "  return nil, elsewhere(\"not cataloged here\")",
    "end"))
  local said: mut {string} = {}
  for _, entry in ipairs(found.catalog) do
    said[#said + 1] = entry.message
  end
  local all = table.concat(said, "|")
  assert(all == "no such option: \1|in: the shown \1|over again \1", all)
end

--- A failure that a function returned by a top-level one gives is cataloged under the documented field of the type the
--- top-level one declares, and else under that function. A nested function that is not returned has no entry, and nor has
--- a fake that a test makes.
local function test_a_failure_of_a_returned_function_is_cataloged()
  local source = lines(
    "local record M",
    "  record Client",
    "    --- Proves.",
    "    prove: function(): nil, Failure",
    "  end",
    "end",
    "function M.client(): M.Client",
    "  local function checked(): nil, Failure",
    "    return nil, Failure.new(\"the value is zero\")",
    "  end",
    "  use(checked)",
    "  return { prove = function(): nil, Failure return nil, Failure.new(\"the proof is wrong\") end }",
    "end",
    "function M.store(): Other.Store",
    "  local function load(): nil, Failure return nil, Failure.new(\"no such session\") end",
    "  local store: Other.Store = { load = load, again = load }",
    "  if use(store) then return store end",
    "  return store",
    "end",
    "local class C",
    "  function dial(self): function(): nil, Failure",
    "    return function(): nil, Failure return nil, Failure.new(\"no such host\") end",
    "  end",
    "end",
    "function M.made(): function(): nil, Failure",
    "  local dial = function(): nil, Failure return nil, Failure.new(\"no such port\") end",
    "  return dial",
    "end",
    -- the object is one of the values the first result may be, and past a cast and a metatable
    "function M.maybe(): (M.Client | false) | (nil, Failure)",
    "  return setmetatable({ prove = function(): nil, Failure return nil, Failure.new(\"the first half\") end }, {})",
    "end",
    "function M.optional(): M.Client?",
    "  return ({ prove = function(): nil, Failure return nil, Failure.new(\"the second half\") end } as M.Client)",
    "end",
    -- a name is the binding it resolves to, and one that something assigns is followed no further
    "function M.named(): M.Client",
    "  local prove = function(): nil, Failure return nil, Failure.new(\"the outer one\") end",
    "  do",
    "    local prove = function(): nil, Failure return nil, Failure.new(\"the inner one\") end",
    "    if use(prove) then return { prove = prove } end",
    "  end",
    "  local changed = function(): nil, Failure return nil, Failure.new(\"the replaced one\") end",
    "  changed = other",
    "  return { prove = changed }",
    "end",
    "return M")
  local held: mut {string} = {}
  for _, entry in ipairs(analyzed(source).catalog) do
    held[#held + 1] = entry.symbol .. " " .. tostring(entry.line) .. ": " .. entry.message
  end
  local said = table.concat(held, "\n")
  assert(said == "M.Client.prove 12: the proof is wrong\nM.store 15: no such session\nC:dial 22: no such host\n" ..
      "M.made 26: no such port\nM.Client.prove 30: the first half\nM.Client.prove 33: the second half\n" ..
      "M.Client.prove 38: the inner one", said)
  assert(#analyzed(source, "m_test.tl").catalog == 0)
  assert(#analyzed(source, "m_fixture.tl").catalog == 0)
end

--- csv's parse refusals, each a [`Failure.at`] at a line and column, are cataloged under the module's prefix: the words an
--- agent searches for when a CSV text is refused.
local function test_csv_parse_refusals_are_cataloged()
  local found = analyzed((assert(Fs.read("cosmic/csv.tl"))), "cosmic/csv.tl")
  local symbols: mut {string: string} = {}
  for _, entry in ipairs(found.catalog) do
    symbols[entry.message] = entry.symbol
  end
  for _, want in ipairs({ "csv: unclosed quote opened", "csv: a quote inside an unquoted field",
      "csv: after a closing quote, expected the delimiter or the end of the line" }) do
    assert(symbols[want] == "refused", want)
  end
  assert(symbols["csv: the record has \1\1, the header \1"] == "refused", "the record count refusal")
end

--- A refusal through the chunk's [`Failure.refuser`] is cataloged with the prefix the refuser gives it, as a program
--- prints it.
local function test_a_refusal_is_cataloged_with_its_refusers_prefix()
  local found = analyzed(lines(
    "local refuse <const> = Failure.refuser(\"tar\")",
    "local function open(): nil, Failure",
    "  return refuse(\"the header is short\")",
    "end",
    "local function close(name: string): nil, Failure",
    "  return refuse(name .. \": \")",
    "end"))
  assert(#found.catalog == 1, tostring(#found.catalog))
  assert(support.nth(found.catalog, 1).message == "tar: the header is short", support.nth(found.catalog, 1).message)
end

--- The translation writes a metatable's `__close` as a method of the class, which is a metamethod row as the field is.
local function test_a_method_named_for_a_metamethod_is_a_metamethod_row()
  local found = analyzed(lines(
    "local class Conn",
    "  mut fd: integer",
    "",
    "  function close(self)",
    "  end",
    "",
    "  function __close(self)",
    "    self.fd = 0",
    "  end",
    "end",
    "return Conn"))
  local kinds: mut {string} = {}
  for _, entry in ipairs(found.docs) do
    kinds[#kinds + 1] = entry.kind .. ":" .. entry.symbol
  end
  assert(table.concat(kinds, " ") == "record:Conn field:fd metamethod:__close method:close", table.concat(kinds, " "))
end

--- A record field's function row keeps the field's doc unless the definition has a `---` doc of its own: a plain `--`
--- note above the definition, or a `---` run of blank lines, does not displace it. The row stays at the definition's
--- line, where the code that runs is.
local function test_a_field_keeps_its_doc_unless_its_definition_has_one()
  local found = analyzed(lines(
    "local record Api",
    "  --- The field's doc.",
    "  only_field: function(): integer",
    "  --- Overridden.",
    "  both: function(): integer",
    "  --- Kept over a note.",
    "  noted: function(): integer",
    "  --- Kept over blank lines.",
    "  blank: function(): integer",
    "  bare: function(): integer",
    "end",
    "function Api.only_field(): integer",
    "  return 1",
    "end",
    "--- The definition's doc.",
    "function Api.both(): integer",
    "  return 2",
    "end",
    "-- A plain note.",
    "function Api.noted(): integer",
    "  return 3",
    "end",
    "---",
    "---",
    "function Api.blank(): integer",
    "  return 4",
    "end",
    "-- The only comment.",
    "function Api.bare(): integer",
    "  return 5",
    "end",
    "return Api"), "api.tl")
  local texts: mut {string: string} = {}
  local at: mut {string: integer} = {}
  for _, entry in ipairs(found.docs) do
    if entry.exported then
      texts[entry.symbol] = entry.text
      at[entry.symbol] = entry.line
    end
  end
  assert(texts["only_field"] == "The field's doc.", tostring(texts["only_field"]))
  assert(at["only_field"] == 12, tostring(at["only_field"]))
  assert(texts["both"] == "The definition's doc.", tostring(texts["both"]))
  assert(texts["noted"] == "Kept over a note.", tostring(texts["noted"]))
  assert(texts["blank"] == "Kept over blank lines.", tostring(texts["blank"]))
  assert(texts["bare"] == "The only comment.", tostring(texts["bare"]))
end

--- What decides is the doc of the definition the field row is lent: the last of a redefined function, and the local
--- function a field is assigned.
local function test_a_field_keeps_its_doc_by_the_definition_it_is_lent()
  local found = analyzed(lines(
    "local record Api",
    "  --- Field doc of redefined.",
    "  redefined: function(): integer",
    "  --- Field doc of noted.",
    "  noted: function(): integer",
    "  --- Field doc of assigned.",
    "  assigned: function(): integer",
    "end",
    "--- The first definition.",
    "function Api.redefined(): integer",
    "  return 1",
    "end",
    "-- A note on the later one.",
    "function Api.redefined(): integer",
    "  return 2",
    "end",
    "-- A note on the local.",
    "local function noted(): integer",
    "  return 3",
    "end",
    "Api.noted = noted",
    "--- The local's doc.",
    "local function assigned(): integer",
    "  return 4",
    "end",
    "Api.assigned = assigned",
    "return Api"), "api.tl")
  local texts: mut {string: string} = {}
  for _, entry in ipairs(found.docs) do
    if entry.exported then
      texts[entry.symbol] = entry.text
    end
  end
  assert(texts["redefined"] == "Field doc of redefined.", tostring(texts["redefined"]))
  assert(texts["noted"] == "Field doc of noted.", tostring(texts["noted"]))
  assert(texts["assigned"] == "The local's doc.", tostring(texts["assigned"]))
end

local function test_the_values_of_an_enum_are_listed_in_order_and_each_carries_its_doc()
  local found = analyzed(lines(
    "local enum Mode",
    "  --- Second in the source.",
    "  \"b\"",
    "  --- First in the alphabet.",
    "  \"a\"",
    "end"))
  local values: mut {string} = {}
  for _, entry in ipairs(found.docs) do
    values[#values + 1] = entry.symbol .. "=" .. entry.text
  end
  assert(table.concat(values, "|") == "Mode=|Mode.b=Second in the source.|Mode.a=First in the alphabet.",
    table.concat(values, "|"))
end

--- A string enum's value is shown as the source writes it, each escape on its one line: `"\r\n"`, not `%q`'s
--- backslash and line break, and a quote, a backslash or another control byte escaped too.
local function test_a_value_of_a_string_enum_is_shown_with_the_source_s_escapes()
  local found = analyzed(lines(
    "local enum LineEnd",
    "  \"\\n\"",
    "  \"\\r\\n\"",
    "  \"a\\\"b\\\\c\\0\\t\"",
    "end"))
  local signatures: mut {string} = {}
  for _, entry in ipairs(found.docs) do
    if entry.kind == "value" then signatures[#signatures + 1] = entry.signature end
  end
  assert(table.concat(signatures, "|") == "\"\\n\"|\"\\r\\n\"|\"a\\\"b\\\\c\\000\\t\"",
    table.concat(signatures, "|"))
end

local function test_a_member_of_an_integer_enum_is_its_name_and_its_integer()
  local found = analyzed(lines(
    "local enum Code: integer",
    "  --- All is well.",
    "  OK = 0",
    "  LOST = -2",
    "end",
    "local enum Mode \"a\" end"))
  local signatures: mut {string} = {}
  for _, entry in ipairs(found.docs) do
    if entry.kind == "value" then
      signatures[#signatures + 1] = entry.symbol .. ":" .. entry.signature .. ":" .. entry.text
    end
  end
  assert(table.concat(signatures, "|") == "Code.OK:OK = 0:All is well.|Code.LOST:LOST = -2:|Mode.a:\"a\":",
    table.concat(signatures, "|"))
end

--- The doc comment is the run above the declaration that is not the end of a line of code.
local function test_a_comment_after_code_is_no_doc_comment_of_what_follows()
  local found = analyzed(lines(
    "local x = 1 --- not a doc",
    "local function f() end",
    "local y = 2",
    "--- A doc.",
    "-- A note beside it.",
    "local function g() end"))
  assert(support.nth(found.docs, 1).symbol == "f" and support.nth(found.docs, 1).text == "", support.nth(found.docs, 1).text)
  assert(support.nth(found.docs, 2).symbol == "g" and support.nth(found.docs, 2).text == "A doc.", support.nth(found.docs, 2).text)
end

--- The head of a function is read to the token before its body, a comment in it left out.
local function test_a_signature_is_the_head_on_one_line()
  local found = analyzed(lines(
    "local record R",
    "end",
    "function R.f(",
    "  a: integer, -- the first",
    "  b: integer",
    "): integer -- a result",
    "  -- the body",
    "  return a + b",
    "end",
    "local function g() end"))
  assert(support.nth(found.docs, 2).signature == "function R.f(a: integer, b: integer): integer", support.nth(found.docs, 2).signature)
  assert(support.nth(found.docs, 3).signature == "local function g()", support.nth(found.docs, 3).signature)
end

--- A marker of the checker ([`internal.build.markers`]) at the end of a declaration is no part of its signature.
local function test_a_signature_is_shown_without_the_marker_that_ends_its_line()
  local found = analyzed(lines(
    "local record R",
    "  n: integer -- declared: key_type",
    "  type Table = {any: any} -- declared: key_type -- checked: any_use",
    "end",
    "return R"))
  local by: mut {string: string} = {}
  for _, entry in ipairs(found.docs) do
    by[entry.source_symbol] = entry.signature
  end
  assert(by["R.n"] == "n: integer", tostring(by["R.n"]))
  assert(by["R.Table"] == "type Table = {any: any}", tostring(by["R.Table"]))
end

--- The comment that opens a file is the module's, unless it ends right above a function, which it documents.
local function test_the_opening_comment_documents_the_module_or_the_function_below_it()
  local function symbols(source: string): string
    local found = analyzed(source)
    local out: mut {string} = {}
    for _, entry in ipairs(found.docs) do
      out[#out + 1] = entry.kind .. ":" .. entry.symbol .. "=" .. entry.text
    end
    return table.concat(out, "|")
  end
  assert(symbols(lines("--- Opens.", "local function open() end")) == "function:open=Opens.")
  assert(symbols(lines("--- A module.", "", "local function open() end")) == "module:=A module.|function:open=")
  -- Above a value the comment is the module's alone, never that value's.
  assert(symbols(lines("--- A module.", "local LIMIT <const> = 3", "return LIMIT")) == "module:=A module.")
  assert(symbols(lines("local a = 1", "--- A value.", "local LIMIT <const> = 3", "return LIMIT")) == "value:LIMIT=A value.")
end

--- A module whose value is typed as a record of another name has a row that names the record, so a lookup by the
--- module's name finds its members: one with no doc comment of its own too, whose row has no text.
local function test_a_module_typed_as_another_record_has_a_row_without_a_doc()
  local function module_row(source: string): string?
    for _, entry in ipairs(analyzed(source).docs) do
      if entry.kind == "module" then return entry.signature .. "=" .. entry.text end
    end
    return nil
  end
  local body = { "local record Box", "  n: integer", "end", "local box: Box = { n = 1 }", "return box" }
  local bare = module_row(lines(table.unpack(body)))
  assert(bare == "local box: Box=", bare)
  assert(module_row(lines("--- Boxes.", "", table.unpack(body))) == "local box: Box=Boxes.")
  -- A module that returns its record by its own name needs no row.
  assert(module_row(lines("local record Box", "  n: integer", "end", "return Box")) == nil)
end

--- A template's module documents what it takes and what it returns, by the path of each type's module, and none of the
--- code it compiles to.
local function test_a_template_documents_what_it_takes_and_renders()
  local function documented(template: string): string
    local source = assert(Template.compile(template, "pages/list.tmpl"))
    local out: mut {string} = {}
    for _, entry in ipairs(analyzed(source, "pages/list.tmpl").docs) do
      assert(entry.exported, entry.symbol)
      if entry.kind == "module" then
        assert(entry.signature == "", entry.signature)
        out[#out + 1] = entry.text
      else
        out[#out + 1] = tostring(entry.line) .. " " .. entry.symbol .. "=" .. entry.signature
      end
    end
    return table.concat(out, "\n")
  end
  local html = documented("{{type List from site.lists}}\n<ul>{{range .items}}{{. | row}}{{end}}</ul>\n" ..
      "{{define row Item}}<li>{{.name}}</li>{{end}}\n")
  assert(html == "An HTML template.\n1 render=function render(d: site.lists.List): cosmic.html.SafeHtml\n" ..
      "3 row=function row(d: site.lists.Item): cosmic.html.SafeHtml", html)
  local plain = documented("{{type List from site.lists}}{{mode text}}\nNo slot.\n")
  assert(plain == "A text template.\n1 render=function render(d: site.lists.List): string", plain)
end

--- A `TODO:` note is the maintainers', never documentation: a module whose opening run of `--` lines is one has no doc.
local function test_a_todo_comment_is_no_module_documentation()
  local function module_text(source: string): string?
    for _, entry in ipairs(analyzed(source).docs) do
      if entry.kind == "module" then
        return entry.text
      end
    end
    return nil
  end
  assert(module_text(lines("-- TODO: make this greet in Klingon too", "", "local x = 1", "return x")) == nil)
  assert(module_text(lines("-- TODO: make this greet", "-- in Klingon too", "", "local x = 1", "return x")) == nil)
  assert(module_text(lines("-- Greets.", "--", "-- TODO: Klingon,", "-- too.", "local x = 1", "return x")) == "Greets.\n")
  assert(module_text(lines("-- Doc.", "--", "-- TODO: later", "--", "-- More doc.", "local x = 1", "return x")) == "Doc.\n\nMore doc.")
  assert(module_text(lines("--- Doc.", "--- TODO: later", "local x = 1", "return x")) == "Doc.")
end

--- The line that declares a table of C bindings is for the build: no doc text shows it, with LF or CR LF line ends, and
--- a line that only holds it among other words stays.
local function test_the_binding_line_is_no_documentation()
  local function module_text(source: string): string?
    for _, entry in ipairs(analyzed(source).docs) do
      if entry.kind == "module" then return entry.text end
    end
    return nil
  end
  assert(module_text(lines("--- A table.", "--- @kind binding", "local x = 1", "return x")) == "A table.")
  assert(module_text("--- A table.\r\n--- @kind binding\r\nlocal x = 1\r\nreturn x\r\n") == "A table.")
  assert((module_text(lines("--- @kind binding", "local x = 1", "return x")) or "") == "")
  assert(module_text(lines("--- A table, @kind binding in prose.", "local x = 1", "return x")) ==
      "A table, @kind binding in prose.")
end

--- The line that opens a module to every importer is for the build too: no doc text shows it.
local function test_the_public_line_is_no_documentation()
  for _, entry in ipairs(analyzed(lines("--- A parser.", "--- @public", "local x = 1", "return x")).docs) do
    if entry.kind == "module" then
      assert(entry.text == "A parser.", entry.text)
      return
    end
  end
  error("the module has no doc")
end
