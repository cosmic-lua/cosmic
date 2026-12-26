--- `cosmic deploy` reads a project's `cloudflare.tl` by running this program, so these start it. Both end before anything is
--- asked of Cloudflare; what comes after that is in `deploy_test.tl`.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local tool_fixture = require("internal.build.tool_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What `cosmic deploy --plan` comes to in a project whose `cloudflare.tl` is `text`.
local function plan(tmp: string, text: string): tool_fixture.Ran
  assert(Fs.write(tmp .. "/cloudflare.tl", text))
  return tool_fixture.cosmic(tmp, { "deploy", "--plan" })
end

local function test_the_file_is_run_and_what_it_returns_is_checked(tmp: string)
  local ran = plan(tmp, [[local type Cloudflare = require("cosmic.cloudflare")
local app: Cloudflare.App = { name = "notes", workers = { { name = "api" } } }
return app
]])
  assert(ran.code == 5 and ran.out == "" and ran.err:find("cloudflare.tl: cloudflare: the Worker api: it has one of", 1, true) ~= nil, ran.err .. ran.out)
end

local function test_a_file_that_does_not_compile_says_where(tmp: string)
  local ran = plan(tmp, [[local type Cloudflare = require("cosmic.cloudflare")
local app: Cloudflare.App = { name = 7, workers = {} }
return app
]])
  assert(ran.code == 4 and ran.out == "" and ran.err:find("cloudflare.tl:2:", 1, true) ~= nil, ran.err .. ran.out)
end
