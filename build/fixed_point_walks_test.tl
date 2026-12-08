--- Where each module the fixed-point fixture (ci/fixtures/fixed_point_test.tl) edits sits among the walks a rebuilt
--- tool is held to: the compiler's identity ([`identity.compiler_modules`]), the writer's
--- ([`identity.writer_modules`]), the code that reads ([`code_identity.coded`], the walk [`CodeWalk.pipeline`]) and
--- the code that works out the tool's stamps (build.stamps and all it requires). Each case of the fixture says
--- whether its edit settles, from where its module sits, but runs only on the weekly run: a require that moves its
--- module into or out of a walk fails here, on every change, instead.
local CodeWalk = require("build.code_walk")
local Store = require("cosmic.store")
local identity = require("build.identity")
local store_lookups = require("build.store_lookups")
-- Required so that a test's store holds them and what they reach: a walk reads [`Store.requires`], which knows only
-- the modules of the test's closure.
local _ = require("build.pipeline")
local _ = require("build.stamps")
local _ = require("build.todos")
local _ = require("build.writer")

local function set_of(names: {string}): {string:boolean}
  local set: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    set[name] = true
  end
  return set
end

--- build.stamps and every module it requires, directly or not, as build/stamps.tl's `code_of` walks them.
local function stamping_code(): {string:boolean}
  local seen: mut {string:boolean} = {}
  local pending: mut {string} = { "build.stamps" }
  while #pending > 0 do
    local name = assert(table.remove(pending))
    if seen[name] ~= true then
      seen[name] = true
      for _, required in ipairs((assert(Store.requires(name)))) do
        pending[#pending + 1] = required
      end
    end
  end
  return seen
end

--- A module the fixture edits, and the walks it is in.
local record Case
  module: string
  --- The fixture's case that edits it.
  case: string
  compiler: boolean
  writer: boolean
  coded: boolean
  stamps: boolean
end

--- The fixture's cases that edit a module's code, each with where its module sits. The `identity` and `fingerprint`
--- cases edit build/identity.tl's definitions of the walks themselves, which no walk's membership says. `outside` (build.todos) is in no walk, so its rebuild is
--- final; a require that brings it into one fails the fixture's case.
local cases: {Case} = {
  { module = "build.todos", case = "outside", compiler = false, writer = false, coded = false, stamps = false },
  { module = "build.plans", case = "compiler", compiler = true, writer = false, coded = false, stamps = true },
  { module = "build.clock", case = "writer", compiler = false, writer = true, coded = false, stamps = false },
  { module = "build.work", case = "staging", compiler = false, writer = false, coded = false, stamps = true },
}

local function test_each_fixed_point_case_s_module_sits_where_the_case_says()
  local compiler = set_of((assert(identity.compiler_modules(store_lookups.requires))))
  local writer = set_of((assert(identity.writer_modules(store_lookups.requires))))
  local coded = set_of((assert(CodeWalk.reach(CodeWalk.pipeline, store_lookups.requires))))
  local stamps = stamping_code()
  local wrong: mut {string} = {}
  local function check(c: Case, walk: string, want: boolean, set: {string:boolean})
    local found = set[c.module] == true
    if found ~= want then
      wrong[#wrong + 1] = c.module .. " (case `" .. c.case .. "`) is " .. (if found then "" else "not " end) .. "in " .. walk
    end
  end
  for _, c in ipairs(cases) do
    check(c, "the compiler's identity", c.compiler, compiler)
    check(c, "the writer's identity", c.writer, writer)
    check(c, "the code that reads", c.coded, coded)
    check(c, "the stamping code", c.stamps, stamps)
  end
  assert(#wrong == 0, "move the require, or the case in ci/fixtures/fixed_point_test.tl and here: " ..
      table.concat(wrong, "; "))
end

--- The links' code identity ([`identity.linker_modules`]) is a part of the writer's: every module of it is in the writer's,
--- and the rest of the writer is not in it, so an edit to build.writer, build.bom or the JSON codec the bill of materials
--- reaches resolves no link again.
local function test_the_link_code_is_a_part_of_the_writer_and_leaves_the_rest_out()
  local writer = set_of((assert(identity.writer_modules(store_lookups.requires))))
  local linker = assert(identity.linker_modules(store_lookups.requires))
  assert(#linker > 0, "the links' code holds no module")
  local found = set_of(linker)
  assert(found["build.link_index"] == true, "build.link_index is not in the links' code")
  for _, name in ipairs(linker) do
    assert(writer[name] == true, name .. " is in the links' code but not in the writer's")
  end
  for _, name in ipairs({ "build.writer", "build.identity", "build.bom", "cosmic.json" }) do
    assert(writer[name] == true, name .. " is not in the writer's identity, so this test checks nothing of it")
    assert(not (found[name] == true), name .. " is in the links' code: an edit to it would resolve every link again")
  end
end
