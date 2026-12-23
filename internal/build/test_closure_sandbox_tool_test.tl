--- What `cosmic test` gives a sandboxed worker of a project: the closure of its tests alone, of the standard library's
--- modules too, which an unsandboxed worker loads whatever its closure holds.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local nested = require("internal.build.nested_test_fixture")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
  requires = { "sandbox" },
}

--- What the `{{if}}` of a text template asks is in the closure of a test of a module that requires [`cosmic.template`] alone.
local function test_a_project_test_renders_a_template_with_an_if(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/greet.tl", [[
local Template = require("cosmic.template")
local record Greet
end
function Greet.to(name: string): string
  return Template.text("hi{{if .name}} {{.name}}{{end}}", { name = name })
end
return Greet
]]))
  assert(Fs.write(root .. "/suite/greet_test.tl", [[
local Greet = require("suite.greet")
local function test_to()
  assert(Greet.to("ann") == "hi ann")
  assert(Greet.to("") == "hi")
end
]]))
  local ran = nested.run({}, { cwd = root, set = { COSMIC_TEST_SANDBOX = "1" } })
  assert(ran.result.ok, ran.text)
end
