--- Tests of the template lowering [`internal.build.driver`] does as it reads modules: a call of a function another module declares
--- to take a template is lowered whatever order the modules are read in, after a read that raised, and again after
--- that module is replaced with another signature.
local Ast = require("lang.ast")
local Driver = require("internal.build.driver")
local Node = require("internal.build.syntax_node")
local Programs = require("lang.check_programs")
local SourceParse = require("internal.build.source_parse")
local TemplateLower = require("internal.build.template_lower")
local Test = require("cosmic.test")

Test.policy{}

local function nothing(_file: string): boolean
  return false
end

--- A build over `files` (pairs of a path and its text) with the small library of the checker's tests as its globals.
local function build_of(files: {{string}}): Driver.Build
  local index = Driver.index(files, nothing)
  local build = Driver.new({
    globals = { Driver.declarations("std", "std.d.tl", Programs.library, {}) },
    adjust = nil, external = { "cosmic.sys" }, types = true,
  })
  build:provide(Driver.files(index))
  return build
end

--- Whether the module `name` of `build` had a template call lowered.
local function lowered(build: Driver.Build, name: string): boolean
  local outcome = assert(build:parsed(name), name)
  return #outcome.splices > 0
end

local TAKER <const> = 'function M.say(text: T.Source, data?: any): string return "" end\n'
local PLAIN <const> = 'function M.say(text: string, data?: any): string return "" end\n'

--- A module `name` that requires `other` and calls its `say` with a template, and declares a `say` of its own (`own`).
local function module_of(other: string, own: string): string
  return 'local T = require("cosmic.template")\nlocal O = require("' .. other .. '")\nlocal M = {}\n' .. own ..
    'function M.run(): string return O.say("{{ .n }}", { n = 1 }) end\nreturn M\n'
end

local function test_a_cycle_lowers_each_call_whichever_module_is_read_first()
  Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })
  for _, first in ipairs({ "a", "b" }) do
    local build = build_of({ { "a.tl", module_of("b", TAKER) }, { "b.tl", module_of("a", TAKER) } })
    assert(lowered(build, first) and lowered(build, if first == "a" then "b" else "a" end), first)
  end
end

local function test_a_read_that_raised_leaves_the_module_to_be_read_again()
  local raised = false
  Driver.lowering({
    lower = function(text: string, name: string, chunk: Ast.Chunk, takes: SourceParse.Takes): SourceParse.Lowered?
      if name == "a.tl" and not raised then
        raised = true
        error("lowering a.tl failed", 0)
      end
      return TemplateLower.lower(text, name, chunk, takes)
    end,
    takers = TemplateLower.takers,
  })
  local build = build_of({ { "a.tl", module_of("c", TAKER) }, { "b.tl", module_of("a", TAKER) },
    { "c.tl", 'local M = {}\nfunction M.say(s: string): string return s end\nreturn M\n' } })
  local ok, why = pcall(build.parsed, build, "a")
  assert(not ok and tostring(why):find("lowering a.tl failed", 1, true) ~= nil, tostring(why))
  Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })
  assert(lowered(build, "b"), "b's call of a.say is lowered once a is read again")
end

local function test_a_replaced_signature_lowers_the_calls_of_the_modules_that_require_it_again()
  Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })
  local plain = 'local M = {}\n' .. PLAIN .. 'return M\n'
  local taker = 'local T = require("cosmic.template")\nlocal M = {}\n' .. TAKER .. 'return M\n'
  local build = build_of({ { "a.tl", plain }, { "b.tl", module_of("a", "") } })
  assert(not lowered(build, "b"), "a plain string is no template")
  assert(build:replace("a", taker) ~= nil)
  assert(lowered(build, "b"), "a's say takes a template now")
  assert(build:replace("a", plain) ~= nil)
  assert(not lowered(build, "b"), "and no longer")
end

local function test_a_replaced_signature_lowers_again_the_modules_the_program_lowered()
  Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })
  local plain = 'local M = {}\n' .. PLAIN .. 'return M\n'
  local taker = 'local T = require("cosmic.template")\nlocal M = {}\n' .. TAKER .. 'return M\n'
  local build = build_of({ { "a.tl", plain }, { "b.tl", module_of("a", "") } })
  build:lower({ "b" })
  assert(not lowered(build, "b"), "a plain string is no template")
  assert(build:replace("a", taker) ~= nil)
  assert(lowered(build, "b"), "a's say takes a template now")
end

--- A reading of the text is taken as its parse, the same tree, and one of another text is not.
local function test_a_reading_of_the_same_text_is_taken_as_its_parse()
  local text = "local M = {}\nreturn M\n"
  local source = Driver.source("a", "a.tl", text, "tl", false)
  local parsed = Node.parsed(text, "a.tl")
  assert(SourceParse.read(source, nil, nil, nil, { text = text, parsed = parsed }).chunk == parsed.chunk,
    "the text was parsed again")
  assert(SourceParse.read(source, text .. "-- more\n", nil, nil, { text = text, parsed = parsed }).chunk ~= parsed.chunk,
    "a reading of another text was taken")
end
