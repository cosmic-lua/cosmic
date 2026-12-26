--- `cosmic deploy` against a stand-in for Cloudflare and for the build. core/wasm/worker_check.mjs runs what goes up.

local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local bare_fixture = require("internal.build.bare_fixture")
local command = require("cmd.cosmic.help.deploy")
local api = require("cmd.cosmic.deploy_api")
local deploy = require("cmd.cosmic.deploy")
local verb_spec = require("cmd.cosmic.verb_spec")

Test.policy{}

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
local record Rules
  html_handling?: string
  not_found_handling?: string
  _headers?: string
  _redirects?: string
end
local record Assets
  jwt: string
  config: Rules
end
local record Metadata
  main_module?: string
  tags: {string}
  annotations: {string:string}
  bindings?: {Bound}
  keep_bindings?: {string}
  migrations?: Migrations
  assets?: Assets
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

--- The metadata of an upload.
local function metadata_of(request: api.Request): Metadata
  return assert(METADATA:decode_into((assert(assert(request.body):match('name="metadata"\r\nContent%-Type: application/json\r\n\r\n(.-)\r\n%-%-cosmic%-')))))
end

local NONE <const> = '{"result":null,"success":false,"errors":[{"code":10007,"message":"This Worker does not exist."}]}'

--- An account that does what it is asked: what it has, and what it was asked.
local class Account
  --- The Workers: the JSON of each one's tags, and of its bindings.
  mut tags: mut {string:string}
  mut bindings: mut {string:string}
  --- The bindings of the newest version, where another runs.
  mut newest: mut {string:string}
  mut files: mut {string:boolean}
  mut open: mut {string:boolean}
  --- The hash on what runs.
  mut content: mut {string:string}
  --- The stores: the ids by `d1/name`.
  mut stores: mut {string:string}
  --- The files that it lacks, by the bucket.
  mut lacks: {string}
  --- What it answers else, by method and path.
  mut answers: {string: Http.Reply}
  mut requests: mut {api.Request}

  --- Has the Worker `name`, as an upload with `metadata` left it.
  function put(self, name: string, metadata: Metadata)
    local tags: mut {string} = {}
    for i, tag in ipairs(metadata.tags) do
      tags[i] = '"' .. tag .. '"'
    end
    self.tags[name] = "[" .. table.concat(tags, ",") .. "]"
    self.files[name] = metadata.assets ~= nil
    self.content[name] = assert(metadata.annotations["workers/tag"])
    local out: mut {string} = {}
    local given: mut {string:boolean} = {}
    for _, bound in ipairs(metadata.bindings or {}) do
      given[bound.name] = true
      out[#out + 1] = '{"type":"' .. bound.type .. '","name":"' .. bound.name .. '"' ..
        (if bound.class_name ~= nil then ',"class_name":"' .. bound.class_name .. '"' else "" end) ..
        (if bound.database_id ~= nil then ',"database_id":"' .. bound.database_id .. '"' else "" end) ..
        (if bound.namespace_id ~= nil then ',"namespace_id":"' .. bound.namespace_id .. '"' else "" end) ..
        (if bound.type == "plain_text" then ',"text":"' .. (bound.text or "") .. '"' else "" end) .. "}"
    end
    for kept in (self.bindings[name] or ""):gmatch('{"type":"secret_text","name":"([%w_]+)"}') do
      if given[kept] ~= true then
        out[#out + 1] = '{"type":"secret_text","name":"' .. kept .. '"}'
      end
    end
    self.bindings[name] = "[" .. table.concat(out, ",") .. "]"
  end

  function answer(self, request: api.Request): Http.Reply
    self.requests[#self.requests + 1] = request
    local given = self.answers[request.method .. " " .. request.path]
    if given ~= nil then return given end
    local path = request.path
    if path == "/workers/subdomain" then return took('{"result":{"subdomain":"mine"}}') end
    if path == "/workers/scripts" then
      local out: mut {string} = {}
      for name, tags in pairs(self.tags) do
        out[#out + 1] = '{"id":"' .. name .. '","tags":' .. tags .. ',"has_assets":' .. tostring(self.files[name] == true) .. "}"
      end
      return took('{"result":[' .. table.concat(out, ",") .. "]}")
    end
    local kind = if path:find("^/d1/database") ~= nil then "d1" elseif path:find("^/storage/kv/namespaces") ~= nil then "kv" else nil end
    if kind ~= nil then
      if request.method == "POST" then
        local name = assert((request.body or ""):match('^{"%l+":"([^"]*)"}$'))
        local id = kind .. "-" .. name
        self.stores[kind .. "/" .. name] = id
        return took(if kind == "d1" then '{"result":{"uuid":"' .. id .. '"}}' else '{"result":{"id":"' .. id .. '"}}' end)
      elseif request.method == "DELETE" then
        return took('{"result":null}')
      end
      local out: mut {string} = {}
      for name, id in pairs(self.stores) do
        if name:sub(1, #kind) == kind then
          out[#out + 1] = if kind == "d1" then '{"uuid":"' .. id .. '","name":"' .. name:sub(4) .. '"}' else '{"id":"' .. id .. '","title":"' .. name:sub(4) .. '"}' end
        end
      end
      return took('{"result":[' .. table.concat(out, ",") .. "]}")
    end
    if path:find("assets-upload-session", 1, true) ~= nil then
      local body = assert(request.body)
      local buckets: mut {string} = {}
      for i, name in ipairs(self.lacks) do
        buckets[i] = '["' .. assert(body:match('"' .. name:gsub("%p", "%%%0") .. '":{"hash":"(%x+)"')) .. '"]'
      end
      return took('{"result":{"jwt":"session","buckets":[' .. table.concat(buckets, ",") .. "]}}")
    elseif path:find("/assets/upload", 1, true) ~= nil then
      return took('{"result":{"jwt":"complete"}}')
    end
    local name = assert(path:match("^/workers/scripts/([^/]+)"))
    if path:find("/settings$") ~= nil then
      return took('{"result":{"bindings":' .. (self.newest[name] or self.bindings[name] or "[]") .. "}}")
    elseif path:find("/deployments$") ~= nil then
      return took('{"result":{"deployments":[{"versions":[{"version_id":"v2"}]},{"versions":[{"version_id":"v1"}]}]}}')
    elseif path:find("/versions/v2$") ~= nil then
      local content = self.content[name]
      return took('{"result":{"id":"v2"' .. (if content ~= nil then ',"annotations":{"workers/tag":"' .. content .. '"}' else "" end) ..
          ',"resources":{"bindings":' .. (self.bindings[name] or "[]") .. "}}}")
    elseif path:find("/subdomain$") ~= nil then
      if request.method == "POST" then
        self.open[name] = assert(request.body):find('"enabled":true', 1, true) ~= nil
      end
      return took('{"result":{"enabled":' .. tostring(self.open[name] == true) .. "}}")
    elseif request.method == "PUT" then
      self:put(name, metadata_of(request))
    end
    return took('{"result":{}}')
  end

  --- What changed anything, a line for each request.
  function changes(self): string
    local out: mut {string} = {}
    for _, request in ipairs(self.requests) do
      if request.method ~= "GET" then out[#out + 1] = request.method .. " " .. request.path end
    end
    return table.concat(out, "\n")
  end
end

--- An account with nothing in it, but that it answers as `answers` say, by method and path.
local function account(answers?: {string: Http.Reply}): Account
  local new: Account = { tags = {}, bindings = {}, newest = {}, files = {}, open = {}, content = {}, stores = {}, lacks = {}, answers = answers or {}, requests = {} }
  return new
end

--- Runs `words` at `at`, in a project whose cloudflare.tl returns `file`, or that has none. The build gives `code` where that is no 0.
local function run(at: Account, words: {string}, file?: string, env?: {string:string}, code?: integer): bare_fixture.Ran
  local variables: mut {string:string} = { CLOUDFLARE_ACCOUNT_ID = "0a1b", CLOUDFLARE_API_TOKEN = "the-token" }
  for name, value in pairs(env or {}) do
    variables[name] = value
  end
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    local function parsed(read: verb_spec.Read): integer
      return deploy.run(read, { out = io.out, err = io.err, env = variables,
        send = function(request: api.Request): Http.Reply?, string return at:answer(request), "" end,
        file = function(): deploy.File return { there = file ~= nil, text = file, code = 0 } end,
        build = function(_: {string}, path: string, name: string): deploy.Built
          if code ~= nil then return { code = code } end
          return { bytes = "\0asm " .. path .. " " .. name, code = 0 }
        end,
        script = function(name: string): string?, string return "// " .. name, "" end })
    end
    return verb_spec.run("deploy", command, bare_fixture.argv("deploy", words), parsed, function(text: string)
      local _, _ = io.out(text)
    end, io.err)
  end)
end

--- The last upload, and its metadata.
local function upload(at: Account): (api.Request, Metadata)
  for i = #at.requests, 1, -1 do
    local request = at.requests[i]!
    if request.method == "PUT" then return request, metadata_of(request) end
  end
  error("nothing went up")
end

--- The metadata of the last upload.
local function metadata_at(at: Account): Metadata
  local _, metadata = upload(at)
  return metadata
end

--- That `ran` was refused with `code`, saying `why`, and that nothing at `at` was changed.
local function refused(at: Account, ran: bare_fixture.Ran, code: integer, why: string)
  assert(ran.code == code and ran.err:find(why, 1, true) ~= nil and ran.out == "", tostring(ran.code) .. ": " .. ran.err .. ran.out)
  assert(at:changes() == "", at:changes())
end

--- An app with every kind of thing.
local function notes(more?: string): string
  return '{"name":"notes","workers":[{"name":"api","program":"cmd/api","copies":"near","secrets":["KEY"],"variables":{"HI":"there"},' ..
    '"d1":{"DB":"notes"},"kv":{"CACHE":"cache"}}' .. (more or "") .. "]}"
end

local function test_a_first_deploy_makes_the_class_and_opens_the_address()
  local at = account()
  local ran = run(at, { "cmd/hello" })
  assert(ran.code == 0 and ran.err == "+ worker/hello: new\n", ran.err)
  assert(ran.out == "https://hello.mine.workers.dev\n", ran.out)
  assert(at:changes() == "PUT /workers/scripts/hello\nPOST /workers/scripts/hello/subdomain", at:changes())
  local request, metadata = upload(at)
  assert(metadata.main_module == "worker.mjs" and assert(request.body):find('"tags":[]', 1, true) ~= nil, "a line with no file is of no app")
  local made = assert(metadata.migrations)
  assert(#made.new_sqlite_classes == 1 and made.new_sqlite_classes[1] == "Program")
  local bindings = assert(metadata.bindings)
  assert(#bindings == 2 and bindings[1]!.name == "PROGRAM")
  local copies = bindings[2]!
  assert(copies.type == "plain_text" and copies.name == "COPIES" and copies.text == "one")
  local body = assert(request.body)
  for _, name in ipairs({ "worker.mjs", "worker_files.mjs", "worker_http.mjs", "worker_stores.mjs", "host.mjs" }) do
    assert(body:find('name="' .. name .. '"; filename="' .. name .. '"\r\nContent-Type: application/javascript+module\r\n\r\n// ' .. name .. "\r\n", 1, true) ~= nil, name)
  end
  assert(body:find('filename="program.wasm"\r\nContent-Type: application/wasm\r\n\r\n\0asm cmd/hello hello\r\n', 1, true) ~= nil)
end

local function test_an_app_is_made_whole_and_then_left_as_it_is()
  local at = account()
  local plan = run(at, { "--plan" }, notes(), { KEY = "k" })
  local new = "+ d1/notes: new\n+ kv/cache: new\n+ worker/api: new\n"
  assert(plan.code == 0 and plan.out == new and at:changes() == "", plan.out .. plan.err)
  local ran = run(at, {}, notes(), { KEY = "a \"b\"" })
  assert(ran.code == 0 and ran.err == new and ran.out == "https://api.mine.workers.dev\n", ran.err)
  local bindings = assert(metadata_at(at).bindings)
  local said: mut {string} = {}
  for _, bound in ipairs(bindings) do
    said[#said + 1] = bound.type .. " " .. bound.name .. " " .. (bound.text or bound.database_id or bound.namespace_id or bound.class_name or "")
  end
  table.sort(said)
  assert(table.concat(said, "\n") == "d1 DB d1-notes\ndurable_object_namespace PROGRAM Program\nkv_namespace CACHE kv-cache\n" ..
      'plain_text COPIES near\nplain_text HI there\nsecret_text KEY a "b"', table.concat(said, "\n"))
  local before = at:changes()
  -- The secret is there, so nobody has to have it.
  ran = run(at, {}, notes())
  assert(ran.code == 0 and ran.err == "= worker/api: as it is\n" and ran.out == "https://api.mine.workers.dev\n", ran.err)
  assert(at:changes() == before, at:changes())
end

local function test_only_what_differs_is_told_and_put()
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  local function differs(file: string, want: string, words?: {string}, env?: {string:string})
    local said = run(at, words or { "--plan" }, file, env)
    assert(said.out .. said.err == want, said.out .. said.err)
  end
  differs(notes():gsub("near", "one"), "~ worker/api: copies = one\n")
  differs(notes():gsub("there", "you"), "~ worker/api: HI\n")
  differs(notes():gsub("cmd/api", "cmd/other"), "~ worker/api: its content\n")
  differs(notes(), "~ worker/api: the secret KEY\n", { "--plan", "--secret", "KEY" }, { KEY = "new" })
  differs(notes():gsub('"DB":"notes"', '"DB":"other"'), "+ d1/other: new\n~ worker/api: DB\n" ..
      "? d1/notes: `cosmic deploy --delete d1/notes` deletes it, with all that it holds\n")
  differs((notes():gsub('"kv":{"CACHE":"cache"}', '"kv":{}'):gsub('%["KEY"%]', "[]")), "~ worker/api: no more CACHE\n" ..
      "? the secret KEY of api, which the Worker keeps: Cloudflare's dashboard deletes it\n" ..
      "? kv/cache: `cosmic deploy --delete kv/cache` deletes it, with all that it holds\n")
  differs(notes():gsub('"secrets":%["KEY"%],"variables":{', '"variables":{"KEY":"plain",'), "~ worker/api: KEY in place of the secret\n")
  differs(notes(',{"name":"api2","program":"cmd/api","workers_dev":false}'), "= worker/api: as it is\n+ worker/api2: new\n")
  -- Another version than the deploy's, and what somebody took away by hand, come back.
  local ours = at.content["api"]
  at.content["api"] = nil
  differs(notes(), "~ worker/api: its content\n")
  at.content["api"] = ours!
  at.bindings["api"] = '[{"type":"secret_text","name":"KEY"},{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Program"}]'
  differs(notes(), "~ worker/api: CACHE, copies = near, DB, HI\n")
  local ran = run(at, {}, notes())
  assert(ran.code == 0, ran.err)
  local _, metadata = upload(at)
  assert(metadata.migrations == nil, "Cloudflare refuses a class that is there")
  assert(table.concat(assert(metadata.keep_bindings), " ") == "secret_text")
  differs(notes(), "= worker/api: as it is\n")
end

local function test_the_address_is_as_the_file_says()
  local at = account({ ["POST /workers/scripts/api/subdomain"] = refusal(500, "") })
  local ran = run(at, {}, notes(), { KEY = "k" })
  assert(ran.code == 5 and ran.err:find("the address of api is not open", 1, true) ~= nil and ran.out == "", ran.err)
  -- A second run goes on from there, with no other upload and no secret.
  at.answers = {}
  local from = #at.requests
  ran = run(at, {}, notes())
  assert(ran.code == 0 and ran.err == "~ worker/api: its address on workers.dev, open\n" and ran.out == "https://api.mine.workers.dev\n", ran.err)
  assert(at.open["api"] == true)
  local closed = notes():gsub('"copies"', '"workers_dev":false,"copies"')
  ran = run(at, {}, closed)
  assert(ran.code == 0 and ran.err == "~ worker/api: its address on workers.dev, closed\n" and ran.out == "", ran.err)
  assert(at.open["api"] == false)
  for i = from + 1, #at.requests do
    assert(at.requests[i]!.method ~= "PUT")
  end
  assert(run(at, { "--plan" }, closed).out == "= worker/api: as it is\n")
end

local function test_an_address_that_a_line_does_not_speak_of_stays()
  local at = account()
  assert(run(at, { "cmd/hello" }).code == 0)
  at.open["hello"] = false
  local ran = run(at, { "cmd/hello" })
  assert(ran.code == 0 and ran.out == "" and ran.err:find("its address is closed", 1, true) ~= nil and at.open["hello"] == false, ran.err)
  -- What is to be closed is closed before new content goes up, and needs no address of the account's.
  at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  at.answers = { ["GET /workers/subdomain"] = refusal(404, NONE) }
  at.requests = {}
  ran = run(at, {}, (notes():gsub('"copies"', '"workers_dev":false,"copies"'):gsub("there", "you")))
  assert(ran.code == 0 and at:changes() == "POST /workers/scripts/api/subdomain\nPUT /workers/scripts/api", at:changes() .. ran.err)
end

local function test_a_program_put_there_by_a_line_can_move_into_a_file()
  local at = account()
  assert(run(at, { "--secret", "OLD", "cmd/api" }, nil, { OLD = "o" }).code == 0)
  -- The line says nothing of what it does not name.
  local again = run(at, { "cmd/api" })
  assert(again.err == "= worker/api: as it is\n", again.err)
  local file = '{"name":"notes","workers":[{"name":"api","program":"cmd/api","secrets":["OLD"]}]}'
  local ran = run(at, {}, file)
  assert(ran.code == 0 and ran.err == "~ worker/api: of the app notes from now on\n", ran.err)
  assert(run(at, {}, file).err == "= worker/api: as it is\n")
  -- And then the line may not, nor another app.
  ran = run(at, { "cmd/api" })
  assert(ran.code == 5 and ran.err:find("is of the app notes: deploy it from there", 1, true) ~= nil, ran.err)
  ran = run(at, {}, (file:gsub("notes", "other")))
  assert(ran.code == 5 and ran.err:find("is of the app notes", 1, true) ~= nil, ran.err)
end

local function test_another_worker_is_never_written_over()
  local ours = '[{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Program"}]'
  for bindings, tags in pairs({ ["[]"] = "null", ['[{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Other"}]'] = "[]",
      ['[{"type":"kv_namespace","name":"PROGRAM"}]'] = '["mine"]' }) do
    local at = account()
    at.tags["site"], at.bindings["site"] = tags, bindings
    refused(at, run(at, { "--name", "site", "cmd/hello" }), 5, "did not make")
  end
  local at = account()
  at.tags["hello"], at.bindings["hello"] = '["cosmic-app=other"]', ours
  refused(at, run(at, { "cmd/hello" }), 5, "of the app other")
  -- One from before there were tags is taken over, and the tags of others stay.
  at.tags["hello"] = '["mine"]'
  assert(run(at, { "cmd/hello" }).code == 0)
  assert(table.concat(metadata_at(at).tags, " "):find("^mine$") ~= nil)
  -- Nor where Cloudflare does not say what is there.
  for path, answer in pairs({ ["GET /workers/scripts/hello/deployments"] = refusal(500, "no"),
      ["GET /workers/scripts/hello/subdomain"] = refusal(500, "no"), ["GET /workers/scripts"] = refusal(500, "no"), ["GET /workers/scripts/hello/versions/v2"] = took("{}") }) do
    local unsure = account({ [path] = answer })
    unsure.tags["hello"], unsure.bindings["hello"] = "[]", ours
    refused(unsure, run(unsure, { "cmd/hello" }), 5, if answer.status == 500 then "HTTP 500" else "the version of hello" end)
  end
end

--- A directory with a site of three files and its rules.
local function site(): string
  local dir = assert(Fs.mkdtemp("cosmic-deploy-test-"))
  assert(Fs.mkdirs(dir .. "/v1"))
  for name, text in pairs({ ["index.html"] = "<p>hi", ["v1/app.js"] = "run()", ["v1/same.txt"] = "run()",
      ["_headers"] = "/*\n  A: b\n", ["_redirects"] = "/ /index.html 200\n" }) do
    assert(Fs.write(dir .. "/" .. name, text))
  end
  return dir
end

local function test_files_go_up_where_cloudflare_lacks_them()
  local dir = site()
  local file = '{"name":"app","workers":[{"name":"site","files":"' .. dir .. '","html_handling":"none","not_found_handling":"404-page"}]}'
  local at = account()
  at.lacks = { "/index.html", "/v1/app.js" }
  local ran = run(at, {}, file)
  assert(ran.code == 0 and ran.out == "https://site.mine.workers.dev\n", ran.err)
  assert(at:changes() == "POST /workers/scripts/site/assets-upload-session\nPOST /workers/assets/upload?base64=true\n" ..
      "POST /workers/assets/upload?base64=true\nPUT /workers/scripts/site\nPOST /workers/scripts/site/subdomain", at:changes())
  local sent: mut {api.Request} = {}
  for _, request in ipairs(at.requests) do
    if request.method == "POST" then sent[#sent + 1] = request end
  end
  local manifest, first = assert(sent[1]!.body), assert(sent[2]!.body)
  assert(sent[1]!.token == nil and sent[2]!.token == "session" and sent[4]!.token == nil)
  -- The rules are no files of the site, and two files of the same bytes and another type are two there.
  assert(manifest:find("_headers", 1, true) == nil and manifest:find("_redirects", 1, true) == nil, manifest)
  assert(manifest:match('app.js":{"hash":"(%x+)"') ~= manifest:match('same.txt":{"hash":"(%x+)"'), manifest)
  assert(first:find("Content-Type: text/html; charset=utf-8\r\n\r\nPHA+aGk=\r\n", 1, true) ~= nil, first)
  local assets = assert(metadata_at(at).assets)
  local config = assets.config
  assert(assets.jwt == "complete" and config.html_handling == "none" and config.not_found_handling == "404-page" and
      config._headers == "/*\n  A: b\n" and config._redirects == "/ /index.html 200\n")
  ran = run(at, { "--plan" }, file)
  assert(ran.out == "= worker/site: as it is\n", ran.out)
  assert(Fs.write(dir .. "/_headers", "/*\n  A: c\n"))
  at.lacks = {}
  ran = run(at, {}, file)
  assert(ran.code == 0 and ran.err == "~ worker/site: its content\n", ran.err)
  assert(assert(metadata_at(at).assets).jwt == "session", "with nothing to send, the first token says that all is there")
  -- A program does not take the place of files, nor the other way.
  local before = at:changes()
  ran = run(at, {}, '{"name":"app","workers":[{"name":"site","program":"cmd/site"}]}')
  assert(ran.code == 5 and ran.err:find("has files there", 1, true) ~= nil and at:changes() == before, ran.err)
  local other = account()
  assert(run(other, { "cmd/hello" }).code == 0)
  before = other:changes()
  ran = run(other, {}, '{"name":"hello","workers":[{"name":"hello","files":"' .. dir .. '"}]}')
  assert(ran.code == 5 and ran.err:find("would be lost", 1, true) ~= nil and other:changes() == before, ran.err)
end

local function test_files_that_cannot_go_leave_the_site_as_it_is()
  local dir = site()
  local file = '{"name":"app","workers":[{"name":"site","files":"' .. dir .. '"}]}'
  local none = account()
  refused(none, run(none, {}, '{"name":"app","workers":[{"name":"site","files":"' .. dir .. '/none"}]}'), 5, "site: ")
  local upload_path = "POST /workers/assets/upload?base64=true"
  for answer, why in pairs({ ['{"result":{}}'] = "did not say that every file is there", ["[]"] = "answer about the files" }) do
    local at = account({ [upload_path] = took(answer) })
    at.lacks = { "/index.html" }
    local ran = run(at, {}, file)
    assert(ran.code == 5 and ran.err:find(why, 1, true) ~= nil and at.tags["site"] == nil, ran.err)
  end
  for name, make in pairs({ [".env"] = function(path: string) assert(Fs.write(path, "KEY=x")) end,
      ["v1/link"] = function(path: string) assert(Fs.symlink("app.js", path)) end }) do
    make(dir .. "/" .. name)
    local at = account()
    refused(at, run(at, {}, file), 5, "site: " .. name .. ": ")
    assert(Fs.remove(dir .. "/" .. name))
  end
  assert(Fs.write(dir .. "/v1/large.bin", string.rep("x", 25 * 1024 * 1024 + 1)))
  local at = account()
  refused(at, run(at, {}, file), 5, "v1/large.bin has 26214401 bytes")
end

local function test_only_what_nothing_uses_is_deleted()
  local at = account()
  assert(run(at, {}, notes(',{"name":"old","program":"cmd/old","d1":{"DB":"old"}}'), { KEY = "k" }).code == 0)
  local before = at:changes()
  local function kept(words: {string}, why: string)
    local ran = run(at, words, notes())
    assert(ran.code == 5 and ran.err:find(why, 1, true) ~= nil and at:changes() == before, ran.err)
  end
  kept({ "--delete", "d1/notes" }, "take it out first")
  kept({ "--delete", "worker/api" }, "take it out first")
  kept({ "--delete", "d1/old" }, "the Worker old still uses")
  kept({ "--delete", "kv/none" }, "no kv/none")
  kept({ "--delete", "worker/none" }, "no Worker none")
  local ran = run(at, {}, notes())
  assert(ran.err == "= worker/api: as it is\n? worker/old: `cosmic deploy --delete worker/old` deletes it, with all that it holds\n" ..
      "? d1/old: `cosmic deploy --delete d1/old` deletes it, with all that it holds\n", ran.err)
  at.tags["other"], at.bindings["other"] = '["cosmic-app=other"]', "[]"
  kept({ "--delete", "worker/other" }, "is of the app other: delete it from there")
  ran = run(at, { "--delete", "worker/old" }, notes())
  assert(ran.code == 0 and ran.out == "- worker/old: deleted\n" and at.requests[#at.requests]!.path == "/workers/scripts/old", ran.err)
  at.tags["old"] = nil
  ran = run(at, { "--delete", "d1/old" }, notes())
  assert(ran.code == 0 and at.requests[#at.requests]!.method .. at.requests[#at.requests]!.path == "DELETE/d1/database/d1-old", ran.err)
end

local function test_the_last_worker_and_one_of_no_file_can_go_too()
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  local none = '{"name":"notes","workers":[]}'
  at.stores["kv/cache"] = nil
  at.stores["kv/my cache"] = "kv-cache"
  local ran = run(at, {}, none)
  assert(ran.code == 0 and ran.err:find("? kv/my cache: `cosmic deploy --delete 'kv/my cache'` deletes it", 1, true) ~= nil, ran.err)
  assert(run(at, { "--delete", "worker/api" }, none).code == 0)
  at.tags["api"] = nil
  assert(run(at, { "--delete", "kv/my cache" }, none).code == 0)
  assert(run(at, { "cmd/hello" }).code == 0)
  at.tags["site"], at.bindings["site"] = "null", "[]"
  local before = at:changes()
  ran = run(at, { "--delete", "worker/site" })
  assert(ran.code == 5 and ran.err:find("did not make", 1, true) ~= nil and at:changes() == before, ran.err)
  ran = run(at, { "--delete", "worker/hello" }, none)
  assert(ran.code == 5 and ran.err:find("where there is no cloudflare.tl", 1, true) ~= nil and at:changes() == before, ran.err)
  assert(run(at, { "--delete", "worker/hello" }).code == 0)
end

local function test_a_version_that_does_not_run_counts_too()
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  -- The newest version has another store and no secret, and somebody went back to the one before.
  at.newest["api"] = '[{"type":"d1","name":"DB","database_id":"d1-other"}]'
  at.stores["d1/other"] = "d1-other"
  local before = at:changes()
  local ran = run(at, { "--delete", "d1/other" }, notes())
  assert(ran.code == 5 and ran.err:find("the Worker api still uses d1/other", 1, true) ~= nil and at:changes() == before, ran.err)
  -- An upload would keep the secrets of the newest one, so this one's has to come again.
  ran = run(at, {}, notes())
  assert(ran.code == 5 and ran.err:find("KEY, a secret of api, is not set here", 1, true) ~= nil and at:changes() == before, ran.err)
end

local function test_a_list_is_read_to_its_end()
  local first: mut {string} = {}
  for i = 1, 100 do
    first[i] = '{"uuid":"' .. tostring(i) .. '","name":"n' .. tostring(i) .. '"}'
  end
  local at = account({ ["GET /d1/database?per_page=100&page=1"] = took('{"result":[' .. table.concat(first, ",") .. "]}"),
    ["GET /d1/database?per_page=100&page=2"] = took('{"result":[{"uuid":"the-id","name":"notes"}]}') })
  local ran = run(at, {}, '{"name":"a","workers":[{"name":"a","program":"cmd/a","d1":{"DB":"notes"}}]}')
  assert(ran.code == 0 and ran.err == "+ worker/a: new\n", ran.err)
  assert(assert(metadata_at(at).bindings)[3]!.database_id == "the-id")
end

local function test_a_secret_comes_from_the_environment()
  local at = account()
  refused(at, run(at, {}, notes()), 5, "KEY, a secret of api, is not set here, and the Worker has none")
  refused(at, run(at, { "--secret", "OTHER" }, notes(), { OTHER = "x" }), 5, "has no such secret")
  refused(at, run(at, { "--secret", "KEY", "cmd/hello" }), 5, "KEY, a secret of hello, is not set here")
  local ran = run(at, { "--secret", "KEY=hidden", "cmd/hello" })
  refused(at, ran, 2, "the name of a variable")
  assert(ran.err:find("hidden", 1, true) == nil, ran.err)
  refused(at, run(at, { "--secret", "KEY", "cmd/hello" }, nil, { KEY = "" }), 5, "is not set here")
  assert(run(at, { "--secret", "KEY", "cmd/hello" }, nil, { KEY = "k" }).code == 0)
  local secret = assert(metadata_at(at).bindings)[3]!
  assert(secret.type == "secret_text" and secret.name == "KEY" and secret.text == "k")
end

local function test_a_line_it_cannot_do_is_refused()
  local at = account()
  refused(at, run(at, {}), 2, "there is no cloudflare.tl here")
  refused(at, run(at, { "cmd/a" }, notes()), 2, "with no program")
  refused(at, run(at, {}, "hello\n" .. notes()), 5, "print nothing")
  refused(at, run(at, { "cmd/a", "cmd/b" }), 2, "one program")
  refused(at, run(at, { "hello" }), 2, "not hello")
  refused(at, run(at, { "cmd/two_words" }), 2, "give another with --name")
  refused(at, run(at, { "--name", "a" }, notes()), 2, "--name is for one program")
  refused(at, run(at, { "--delete", "d1/a", "--plan" }, notes()), 2, "--delete goes alone")
  for _, what in ipairs({ "d1", "d1/", "r2/a", "worker/A" }) do
    refused(at, run(at, { "--delete", what }, notes()), 2, "--delete takes")
  end
  for _, name in ipairs({ "", "Hello", "a/b", "-a", "a-", ("a"):rep(64), "PROGRAM" }) do
    refused(at, run(at, { "--name=" .. name, "cmd/hello" }), 2, "at most 63")
  end
  refused(at, run(at, { "--secret", "COPIES", "cmd/hello" }, nil, { COPIES = "x" }), 2, "gives the program COPIES")
  refused(at, run(at, { "cmd/hello" }, nil, { CLOUDFLARE_API_TOKEN = "" }), 5, "CLOUDFLARE_API_TOKEN is not set")
  refused(at, run(at, { "cmd/hello" }, nil, { CLOUDFLARE_ACCOUNT_ID = "../x" }), 5, "no account's id")
  assert(run(at, { "--name", "two-words", "/tree/cmd/two_words/" }).code == 0)
end

local function test_a_failure_says_what_failed()
  local at = account()
  refused(at, run(at, { "cmd/hello" }, nil, nil, 4), 4, "")
  for path, asked in pairs({ ["/workers/scripts"] = "Workers Scripts", ["/d1/database?per_page=100&page=1"] = "D1", ["/storage/kv/namespaces?per_page=100&page=1"] = "Workers KV Storage" }) do
    local shut = account({ ["GET " .. path] = refusal(403, '{"errors":[{"code":10000,"message":"Authentication error"}]}') })
    refused(shut, run(shut, {}, notes(), { KEY = "k" }), 5, "Authentication error (10000); CLOUDFLARE_API_TOKEN must be a token that may edit " .. asked .. " ")
  end
  local homeless = "account's workers.dev subdomain: Cloudflare refused"
  for i, answer in ipairs({ refusal(404, NONE), took('{"result":{}}'), refusal(500, "") }) do
    local none = account({ ["GET /workers/subdomain"] = answer })
    refused(none, run(none, { "cmd/hello" }), 5, if i == 3 then homeless else "no workers.dev subdomain: choose one" end)
  end
  local large = account({ ["PUT /workers/scripts/hello"] = refusal(413, '{"errors":[{"code":10027,"message":"too large"}]}') })
  local ran = run(large, { "cmd/hello" })
  assert(ran.code == 5 and ran.err:find("too large", 1, true) ~= nil and ran.out == "", ran.err)
  local shut = account({ ["POST /workers/scripts/hello/subdomain"] = refusal(500, "") })
  ran = run(shut, { "cmd/hello" })
  assert(ran.code == 5 and ran.err:find("is in place, but the address of hello is not open", 1, true) ~= nil, ran.err)
end
