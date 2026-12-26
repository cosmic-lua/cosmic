--- A `cmd/deploy` of a project, run by this program from its source. It ends before anything is asked of Cloudflare; what comes
--- after that is in `deploy_test.tl`.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local deploy = require("cosmic.cloudflare.deploy")
local source_run = require("internal.cosmic.source_run")
local tool_fixture = require("internal.build.tool_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_a_program_of_the_project_is_the_deploy(tmp: string)
  assert(Fs.mkdirs(tmp .. "/cmd/deploy"))
  local function run(worker: string, ...: string): tool_fixture.Ran
    assert(Fs.write(tmp .. "/cmd/deploy/main.tl", 'local Cloudflare = require("cosmic.cloudflare")\n\n' ..
        'local app: Cloudflare.App = { name = "notes", workers = { { name = "api"' .. worker .. " } } }\n" ..
        "return function(argv: {string}): integer return Cloudflare.main(app, argv) end\n"))
    return tool_fixture.cosmic(tmp, { "cmd/deploy/main.tl", ... })
  end
  local helped = run(', program = "cmd/api"', "--help")
  assert(helped.code == 0 and helped.out:find("^usage: deploy %[%-%-plan%]") ~= nil, helped.out .. helped.err)
  local wrong = run("")
  assert(wrong.code == 5 and wrong.out == "" and wrong.err:find("the Worker api: it has one of `program` and `files`", 1, true) ~= nil, wrong.err)
end

--- Run from its source, a deploy has `cosmic` build a program, and does not look for one that it carries.
local function test_a_deploy_from_source_builds()
  local before = source_run.script
  source_run.script = "cmd/deploy/main.tl"
  local module, why = deploy.world({}).build("cmd/gone", "gone")
  source_run.script = before
  assert(module == nil and why == "cmd/gone does not build", why)
end
