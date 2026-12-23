--- [`internal.build.trusted`] over the databases of small trees: the declarations and the markers a file reaches, and
--- those it does not.

local docs_fixture = require("internal.build.docs_fixture")
local trusted = require("internal.build.trusted")

--- A tree of cosmic's own shape: `app` reaches `low`, which uses two members of a declaration of C functions and requires
--- another it uses nothing of, and `other` is reached by neither.
local FILES <const>: {string: string} = {
  ["internal/cosmic/drum.d.tl"] = "--- @kind binding\nlocal record drum\n  hit: function(integer): integer\n" ..
    "  roll: function()\n  mute: function()\nend\nreturn drum\n",
  ["internal/cosmic/bell.d.tl"] = "--- @kind binding\nlocal record bell\n  ring: function()\nend\nreturn bell\n",
  ["cosmic/low.tl"] = 'local drum = require("internal.cosmic.drum")\nlocal _ = require("internal.cosmic.bell")\n' ..
    "local record low\nend\nfunction low.twice(n: integer): integer\n  local once = drum.hit(n)\n  return once + drum.hit(n)\nend\n" ..
    "function low.long()\n  drum.roll()\nend\nlocal _ = 1 -- why -- declared: float_key -- checked: any_use, cast_refused*2\n" ..
    "return low\n",
  ["cosmic/app.tl"] = "--- An app.\nlocal record app\nend\nfunction app.run(): integer\n" ..
    '  local low = require("cosmic.low")\n  return low.twice(1)\nend\nreturn app\n',
  ["cosmic/other.tl"] = 'local drum = require("internal.cosmic.drum")\nlocal record other\nend\n' ..
    "function other.quiet()\n  drum.mute()\nend\nlocal _ = 1 -- checked: map_field\nreturn other\n",
}

--- `reach`, a line for each thing it holds.
local function lines(reach: trusted.Reach): string
  local out: mut {string} = {}
  for _, one in ipairs(reach.declared) do
    out[#out + 1] = one.file .. ":" .. tostring(one.line) .. " " .. one.module .. " " .. one.symbol .. " " ..
      tostring(one.uses) .. " " .. one.first
  end
  for _, one in ipairs(reach.held) do
    out[#out + 1] = one.file .. ":" .. tostring(one.line) .. " " .. one.stage .. " " .. one.code .. " " .. tostring(one.count)
  end
  return table.concat(out, "\n")
end

--- A `require` inside a function is followed; a member used twice is listed once, with its first place; a module of C
--- functions with no member used is listed in whole; what only another file uses is not listed.
local function test_a_file_reaches_what_its_requires_use(tmp: string)
  local db = docs_fixture.database(tmp, FILES)
  local reach = assert(trusted.reach({ { handle = db, marked = true } }, { "cosmic/app.tl" }))
  assert(reach.modules == 2, tostring(reach.modules))
  local said = lines(reach)
  assert(said == table.concat({
    "internal/cosmic/bell.d.tl:2 internal.cosmic.bell  0 cosmic/low.tl",
    "internal/cosmic/drum.d.tl:3 internal.cosmic.drum hit 2 cosmic/low.tl:6",
    "internal/cosmic/drum.d.tl:4 internal.cosmic.drum roll 1 cosmic/low.tl:10",
    "cosmic/low.tl:12 checked any_use 1",
    "cosmic/low.tl:12 checked cast_refused 2",
    "cosmic/low.tl:12 declared float_key 1",
  }, "\n"), said)
end

--- What a module of declarations requires is reached with it, and is no module read.
local function test_declarations_require_declarations(tmp: string)
  local db = docs_fixture.database(tmp, {
    ["internal/cosmic/drum.d.tl"] = '--- @kind binding\nlocal type Bell = require("internal.cosmic.bell")\n' ..
      "local record drum\n  bell: Bell\n  hit: function(integer): integer\nend\nreturn drum\n",
    ["internal/cosmic/bell.d.tl"] = FILES["internal/cosmic/bell.d.tl"]!,
    ["cosmic/low.tl"] = 'local drum = require("internal.cosmic.drum")\nlocal record low\nend\n' ..
      "function low.one(): integer\n  return drum.hit(1)\nend\nreturn low\n",
  })
  local reach = assert(trusted.reach({ { handle = db, marked = true } }, { "cosmic/low.tl" }))
  local said = lines(reach)
  assert(reach.modules == 1 and said == "internal/cosmic/bell.d.tl:2 internal.cosmic.bell  0 internal.cosmic.drum\n" ..
      "internal/cosmic/drum.d.tl:5 internal.cosmic.drum hit 1 cosmic/low.tl:5", said)
end

--- A module that requires declarations with no use of them recorded, as the program's own modules do, rests on them in
--- whole, though another file uses a member.
local function test_a_member_does_not_hide_the_module(tmp: string)
  local db = docs_fixture.database(tmp, {
    ["internal/cosmic/drum.d.tl"] = FILES["internal/cosmic/drum.d.tl"]!,
    ["cosmic/low.tl"] = 'local _ = require("internal.cosmic.drum")\nlocal record low\nend\nreturn low\n',
    ["cosmic/app.tl"] = 'local low = require("cosmic.low")\nlocal drum = require("internal.cosmic.drum")\ndrum.roll()\nreturn low\n',
  })
  local reach = assert(trusted.reach({ { handle = db, marked = true } }, { "cosmic/app.tl" }))
  local said = lines(reach)
  assert(said == "internal/cosmic/drum.d.tl:2 internal.cosmic.drum  0 cosmic/low.tl\n" ..
      "internal/cosmic/drum.d.tl:4 internal.cosmic.drum roll 1 cosmic/app.tl:3", said)
end

--- Each path adds its modules, a directory all below it, and a path of no module is refused by name.
local function test_paths(tmp: string)
  local db = docs_fixture.database(tmp, FILES)
  local sources: {trusted.Source} = { { handle = db, marked = true } }
  local all = assert(trusted.reach(sources, { "cosmic" }))
  assert(all.modules == 3 and lines(all):find("drum mute 1 cosmic/other.tl:5", 1, true) ~= nil, lines(all))
  local same = assert(trusted.reach(sources, { "cosmic/app.tl", "cosmic/low.tl", "cosmic/other.tl" }))
  assert(lines(same) == lines(all), lines(same))
  local none, why = trusted.reach(sources, { "cosmic/app.tl", "cosmic/nowhere.tl" })
  assert(none == nil and why:find("cosmic/nowhere.tl", 1, true) ~= nil, why)
end

--- A project's module is read from its own database and the library's from the next; words like a marker in a project's
--- file are a comment, and only a module of the first database is a file to ask for.
local function test_a_project_beside_the_library(tmp: string)
  local own = docs_fixture.database(tmp, { ["tool.tl"] =
      'local app = require("cosmic.app")\nlocal n = app.run() -- checked: map_field\nreturn n\n' })
  local library = docs_fixture.database(tmp, FILES)
  local sources: {trusted.Source} = { { handle = own, marked = false }, { handle = library, marked = true } }
  local reach = assert(trusted.reach(sources, { "tool.tl" }))
  local said = lines(reach)
  assert(reach.modules == 3 and said:find("map_field", 1, true) == nil, said)
  assert(said:find("drum hit 2 cosmic/low.tl:6", 1, true) ~= nil and said:find("cast_refused 2", 1, true) ~= nil, said)
  local none, _ = trusted.reach(sources, { "cosmic/app.tl" })
  assert(none == nil, "a file of the library was found in the project")
end
