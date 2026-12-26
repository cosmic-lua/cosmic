--- `cosmic deploy` against a stand-in for Cloudflare and for the build. core/wasm/worker_check.mjs runs what goes up.

local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local bare_fixture = require("internal.build.bare_fixture")
local command = require("cmd.cosmic.help.deploy")
local deploy = require("cmd.cosmic.deploy")
local verb_spec = require("cmd.cosmic.verb_spec")

local record Bound
  type: string
  name: string
  class_name?: string
  database_id?: string
  namespace_id?: string
  text?: string
end
local record Migrations
  new_tag: string
  new_sqlite_classes: {string}
end
local record Metadata
  main_module: string
  bindings: {Bound}
  keep_bindings: {string}
  migrations?: Migrations
end
local METADATA <const> = Shape.record_of("Metadata")

--- What Cloudflare answers where it does what it is asked.
local function took(body: string): Http.Reply
  return { status = 200, headers = {}, body = body }
end

--- What it answers where it does not.
local function refusal(status: integer, body: string): Http.Reply
  return { status = status, headers = {}, body = body }
end

local NONE <const> = '{"result":null,"success":false,"errors":[{"code":10007,"message":"This Worker does not exist."}]}'
local OURS <const> = '{"result":{"bindings":[{"type":"secret_text","name":"KEY"},' ..
  '{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Program"}]}}'

--- What came of a line.
local record Came
  ran: bare_fixture.Ran
  requests: mut {deploy.Request}
  --- The programs built, each by path and name.
  built: mut {string}
end

--- Runs `words` at a Cloudflare that has no Worker, but where `answers` say else by method and path. The build gives `code` where that is no 0.
local function run(words: {string}, answers?: {string: Http.Reply}, env?: {string:string}, code?: integer): Came
  local requests: mut {deploy.Request} = {}
  local built: mut {string} = {}
  local variables: mut {string:string} = { CLOUDFLARE_ACCOUNT_ID = "0a1b", CLOUDFLARE_API_TOKEN = "the-token" }
  for name, value in pairs(env or {}) do
    variables[name] = value
  end
  local ran = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    local function parsed(read: verb_spec.Read): integer
      return deploy.run(read, { out = io.out, err = io.err, env = variables,
        send = function(request: deploy.Request): Http.Reply?, string
          requests[#requests + 1] = request
          local given = answers and answers[request.method .. " " .. request.path]
          if given ~= nil then return given, "" end
          if request.path == "/workers/subdomain" then
            return took('{"result":{"subdomain":"mine"}}'), ""
          end
          if request.path:find("/settings$") ~= nil then return refusal(404, NONE), "" end
          return took('{"result":{"enabled":true}}'), ""
        end,
        build = function(_: {string}, path: string, name: string): deploy.Built
          built[#built + 1] = path .. " " .. name
          if code ~= nil then return { code = code } end
          return { bytes = "\0asm the program", code = 0 }
        end,
        script = function(name: string): string?, string return "// " .. name, "" end })
    end
    return verb_spec.run("deploy", command, bare_fixture.argv("deploy", words), parsed, function(text: string)
      local _, _ = io.out(text)
    end, io.err)
  end)
  return { ran = ran, requests = requests, built = built }
end

--- The request that uploads, and its metadata.
local function upload(came: Came): (deploy.Request, Metadata)
  for _, request in ipairs(came.requests) do
    if request.method == "PUT" then
      local text = assert(assert(request.body):match('name="metadata"\r\nContent%-Type: application/json\r\n\r\n(.-)\r\n%-%-cosmic%-'))
      return request, assert(METADATA:decode_into(text))
    end
  end
  error("nothing went up: " .. came.ran.err)
end

--- That the line is refused with `code`, saying `why`, and that nothing went up.
local function refused(came: Came, code: integer, why: string)
  assert(came.ran.code == code and came.ran.err:find(why, 1, true) ~= nil and came.ran.out == "",
    tostring(came.ran.code) .. ": " .. came.ran.err .. came.ran.out)
  for _, request in ipairs(came.requests) do
    assert(request.method == "GET", request.method .. " " .. request.path)
  end
end

local function test_a_first_deploy_makes_the_class_and_opens_the_address()
  local came = run({ "cmd/hello" })
  assert(came.ran.code == 0 and came.ran.err == "", came.ran.err)
  assert(came.ran.out == "https://hello.mine.workers.dev\n", came.ran.out)
  assert(#came.built == 1 and came.built[1] == "cmd/hello hello")
  local request, metadata = upload(came)
  assert(request.path == "/workers/scripts/hello")
  assert(metadata.main_module == "worker.mjs")
  local made = assert(metadata.migrations)
  assert(#made.new_sqlite_classes == 1 and made.new_sqlite_classes[1] == "Program")
  assert(#metadata.bindings == 2 and metadata.bindings[1]!.name == "PROGRAM")
  local copies = metadata.bindings[2]!
  assert(copies.type == "plain_text" and copies.name == "COPIES" and copies.text == "one")
  local _, near = upload(run({ "--near", "cmd/hello" }))
  assert(near.bindings[2]!.text == "near")
  local body = assert(request.body)
  for _, name in ipairs({ "worker.mjs", "worker_files.mjs", "worker_http.mjs", "worker_stores.mjs", "host.mjs" }) do
    assert(body:find('name="' .. name .. '"; filename="' .. name .. '"\r\nContent-Type: application/javascript+module\r\n\r\n// ' .. name .. "\r\n", 1, true) ~= nil, name)
  end
  assert(body:find('filename="program.wasm"\r\nContent-Type: application/wasm\r\n\r\n\0asm the program\r\n', 1, true) ~= nil)
  local last = came.requests[#came.requests]!
  assert(last.method == "POST" and last.path == "/workers/scripts/hello/subdomain")
end

local function test_a_later_deploy_keeps_the_class_the_secrets_and_a_closed_address()
  local there = { ["GET /workers/scripts/hello/settings"] = took(OURS) }
  local came = run({ "cmd/hello" }, there)
  assert(came.ran.code == 0 and came.ran.out == "https://hello.mine.workers.dev\n", came.ran.err)
  local _, metadata = upload(came)
  assert(metadata.migrations == nil, "Cloudflare refuses a class that is there")
  assert(table.concat(metadata.keep_bindings, " "):find("secret_text", 1, true) ~= nil)
  for _, request in ipairs(came.requests) do
    assert(request.method ~= "POST")
  end
  came = run({ "cmd/hello" }, { ["GET /workers/scripts/hello/settings"] = took(OURS),
    ["GET /workers/scripts/hello/subdomain"] = took('{"result":{"enabled":false}}') })
  assert(came.ran.code == 0 and came.ran.out == "" and came.ran.err:find("turn that on", 1, true) ~= nil, came.ran.err)
end

local function test_another_worker_is_never_written_over()
  for _, other in ipairs({ '{"result":{"bindings":[]}}', '{"result":{}}',
      '{"result":{"bindings":[{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Other"}]}}' }) do
    local came = run({ "--name", "site", "cmd/hello" }, { ["GET /workers/scripts/site/settings"] = took(other) })
    refused(came, 5, "did not make")
    assert(#came.built == 0)
  end
  -- Nor where Cloudflare does not say whether there is one.
  refused(run({ "cmd/hello" }, { ["GET /workers/scripts/hello/settings"] = refusal(500, "no") }), 5, "HTTP 500")
  refused(run({ "cmd/hello" }, { ["GET /workers/scripts/hello/settings"] = refusal(404, "no") }), 5, "HTTP 404")
  refused(run({ "cmd/hello" }, { ["GET /workers/scripts/hello/settings"] = took("{}") }), 5, "answer about hello")
end

local function test_a_variable_goes_up_as_a_secret()
  local _, metadata = upload(run({ "--env", "KEY", "--env=EMPTY", "cmd/hello" }, nil, { KEY = "a \"b\"", EMPTY = "" }))
  assert(#metadata.bindings == 4)
  local key = metadata.bindings[3]!
  assert(key.type == "secret_text" and key.name == "KEY" and key.text == "a \"b\"")
  refused(run({ "--env", "KEY", "cmd/hello" }), 5, "not set")
  for _, name in ipairs({ "PROGRAM", "COPIES" }) do
    refused(run({ "--env", name, "cmd/hello" }, nil, { [name] = "x" }), 2, "itself")
  end
  local came = run({ "--env", "KEY=hidden", "cmd/hello" })
  refused(came, 2, "the name of a variable")
  assert(came.ran.err:find("hidden", 1, true) == nil, came.ran.err)
end

local function test_a_store_is_bound_by_its_id()
  local _, metadata = upload(run({ "--near", "--d1", "DB=0a-1b", "--kv=CACHE=2c", "cmd/hello" }))
  assert(#metadata.bindings == 4)
  local db, cache = metadata.bindings[3]!, metadata.bindings[4]!
  assert(db.type == "d1" and db.name == "DB" and db.database_id == "0a-1b")
  assert(cache.type == "kv_namespace" and cache.name == "CACHE" and cache.namespace_id == "2c")
  for _, kept in ipairs({ "d1", "kv_namespace" }) do
    assert((" " .. table.concat(metadata.keep_bindings, " ") .. " "):find(" " .. kept .. " ", 1, true) ~= nil, kept)
  end
  refused(run({ "--d1", "DB", "cmd/hello" }), 2, "NAME=<id>")
  refused(run({ "--d1", "D B=1", "cmd/hello" }), 2, "the name of a variable")
  refused(run({ "--d1", "X=1", "--kv", "X=2", "cmd/hello" }), 2, "twice")
  refused(run({ "--env", "X", "--kv", "X=2", "cmd/hello" }, nil, { X = "x" }), 2, "twice")
end

local function test_a_line_it_cannot_do_is_refused()
  refused(run({}), 2, "one program")
  refused(run({ "cmd/a", "cmd/b" }), 2, "one program")
  refused(run({ "hello" }), 2, "not hello")
  refused(run({ "cmd/two_words" }), 2, "--name must give")
  for _, name in ipairs({ "", "Hello", "a/b", "-a", "a-", ("a"):rep(64) }) do
    refused(run({ "--name=" .. name, "cmd/hello" }), 2, "--name takes")
  end
  assert(run({ "--name", "two-words", "/tree/cmd/two_words/" }).ran.code == 0)
  refused(run({ "cmd/hello" }, nil, { CLOUDFLARE_API_TOKEN = "" }), 5, "CLOUDFLARE_API_TOKEN is not set")
  refused(run({ "cmd/hello" }, nil, { CLOUDFLARE_ACCOUNT_ID = "../x" }), 5, "no account's id")
end

local function test_a_failure_says_what_failed()
  refused(run({ "cmd/hello" }, nil, nil, 4), 4, "")
  refused(run({ "cmd/hello" }, { ["GET /workers/scripts/hello/settings"] =
      refusal(403, '{"errors":[{"code":10000,"message":"Authentication error"}]}') }), 5, "Authentication error (10000); CLOUDFLARE_API_TOKEN must")
  refused(run({ "cmd/hello" }, { ["GET /workers/subdomain"] = refusal(404, NONE) }), 5, "no workers.dev subdomain: choose one")
  refused(run({ "cmd/hello" }, { ["GET /workers/subdomain"] = refusal(500, "") }), 5, "account's workers.dev subdomain: Cloudflare refused")
  refused(run({ "cmd/hello" }, { ["GET /workers/subdomain"] = took('{"result":{}}') }), 5, "no workers.dev subdomain")
  local came = run({ "cmd/hello" }, { ["PUT /workers/scripts/hello"] = refusal(413, '{"errors":[{"code":10027,"message":"too large"}]}') })
  assert(came.ran.code == 5 and came.ran.err:find("too large", 1, true) ~= nil and came.ran.out == "", came.ran.err)
  came = run({ "cmd/hello" }, { ["POST /workers/scripts/hello/subdomain"] = refusal(500, "") })
  assert(came.ran.code == 5 and came.ran.err:find("is in place, but has no address", 1, true) ~= nil, came.ran.err)
end
