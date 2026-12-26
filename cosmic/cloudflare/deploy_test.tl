--- A deploy against a stand-in for Cloudflare and for the build. core/wasm/worker_check.mjs runs what goes up.

local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local definition = require("cosmic.cloudflare.definition")
local remote = require("cosmic.cloudflare.remote")
local deploy = require("cosmic.cloudflare.deploy")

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
--- An app, which the tests write as JSON.
local record Written
  app: definition.App
end
local WRITTEN <const> = Shape.record_of("Written")

--- How a run ended.
local record Ran
  code: integer
  out: string
  err: string
end

--- What Cloudflare answers where it does what it is asked.
local function took(body: string): Http.Reply
  return { status = 200, headers = {}, body = body }
end

--- What it answers where it does not.
local function refusal(status: integer, body: string): Http.Reply
  return { status = status, headers = {}, body = body }
end

--- The metadata of an upload.
local function metadata_of(request: remote.Request): Metadata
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
  mut previews: mut {string:boolean}
  --- The hash on what runs.
  mut content: mut {string:string}
  --- The stores: the ids by `d1/name`.
  mut stores: mut {string:string}
  --- The files that it lacks, by the bucket.
  mut lacks: {string}
  --- What it answers else, by method and path.
  mut answers: {string: Http.Reply}
  mut requests: mut {remote.Request}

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

  function answer(self, request: remote.Request): Http.Reply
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
        self.previews[name] = assert(request.body):find('"previews_enabled":true', 1, true) ~= nil
      end
      return took('{"result":{"enabled":' .. tostring(self.open[name] == true) ..
          ',"previews_enabled":' .. tostring(self.previews[name] == true) .. "}}")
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
  local new: Account = { tags = {}, bindings = {}, newest = {}, files = {}, open = {}, previews = {}, content = {}, stores = {}, lacks = {}, answers = answers or {}, requests = {} }
  return new
end

--- Runs `words` at `at` for the app that `json` says. No program builds where `broken` is true, and
--- nothing goes to standard output where `full` is.
local function run(at: Account, words: {string}, json: string, env?: {string:string}, broken?: boolean, full?: boolean): Ran
  local variables: mut {string:string} = { CLOUDFLARE_ACCOUNT_ID = "0a1b", CLOUDFLARE_API_TOKEN = "the-token" }
  for name, value in pairs(env or {}) do
    variables[name] = value
  end
  local app = assert(definition.check(assert(WRITTEN:strict():decode_into('{"app":' .. json .. "}")).app))
  local out, err = "", ""
  local code = deploy.run(app, words, { env = variables,
    out = function(line: string): string
      if full == true then return "no space left" end
      out = out .. line .. "\n"
      return ""
    end,
    err = function(line: string) err = err .. line .. "\n" end,
    send = function(request: remote.Request): Http.Reply?, string return at:answer(request), "" end,
    build = function(path: string, name: string): string?, string
      if broken == true then return nil, path .. " does not build" end
      return "\0asm " .. path .. " " .. name, ""
    end,
    script = function(name: string): string?, string return "// " .. name, "" end })
  return { code = code, out = out, err = err }
end

--- The last upload, and its metadata.
local function upload(at: Account): (remote.Request, Metadata)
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
local function refused(at: Account, ran: Ran, code: integer, why: string)
  assert(ran.code == code and ran.err:find(why, 1, true) ~= nil and ran.out == "", tostring(ran.code) .. ": " .. ran.err .. ran.out)
  assert(at:changes() == "", at:changes())
end

--- An app of one program.
local HELLO <const> = '{"name":"hello","workers":[{"name":"hello","program":"cmd/hello"}]}'

--- An app with every kind of thing.
local function notes(more?: string): string
  return '{"name":"notes","workers":[{"name":"api","program":"cmd/api","copies":"near","secrets":["KEY"],"variables":{"HI":"there"},' ..
    '"d1":{"DB":"notes"},"kv":{"CACHE":"cache"}}' .. (more or "") .. "]}"
end

local function test_a_first_deploy_makes_the_class_and_opens_the_address()
  local at = account()
  local ran = run(at, {}, HELLO)
  assert(ran.code == 0 and ran.err == "+ worker/hello: new\n", ran.err)
  assert(ran.out == "https://hello.mine.workers.dev\n", ran.out)
  assert(at:changes() == "PUT /workers/scripts/hello\nPOST /workers/scripts/hello/subdomain", at:changes())
  local request, metadata = upload(at)
  assert(metadata.main_module == "worker.mjs" and metadata.tags[1] == "cosmic-app=hello")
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
      "? d1/notes: `--delete d1/notes` deletes it, with all that it holds\n")
  differs((notes():gsub('"kv":{"CACHE":"cache"}', '"kv":{}'):gsub('%["KEY"%]', "[]")), "~ worker/api: no more CACHE\n" ..
      "? the secret KEY of api, which the Worker keeps: Cloudflare's dashboard deletes it\n" ..
      "? kv/cache: `--delete kv/cache` deletes it, with all that it holds\n")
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
  assert(ran.code == 5 and ran.err:find("its address is not as the app says", 1, true) ~= nil and ran.out == "", ran.err)
  -- A second run goes on from there, with no other upload and no secret.
  at.answers = {}
  local from = #at.requests
  ran = run(at, {}, notes())
  assert(ran.code == 0 and ran.err == "~ worker/api: its address on workers.dev, open\n" and ran.out == "https://api.mine.workers.dev\n", ran.err)
  assert(at.open["api"] == true)
  at.previews["api"] = true
  assert(run(at, {}, notes()).err == "~ worker/api: no address for each version\n" and at.open["api"] == true and at.previews["api"] == false)
  local closed = notes():gsub('"copies"', '"workers_dev":false,"copies"')
  ran = run(at, {}, closed)
  assert(ran.code == 0 and ran.err == "~ worker/api: its address on workers.dev, closed\n" and ran.out == "", ran.err)
  assert(at.open["api"] == false)
  for i = from + 1, #at.requests do
    assert(at.requests[i]!.method ~= "PUT")
  end
  assert(run(at, { "--plan" }, closed).out == "= worker/api: as it is\n")
end

local function test_an_address_is_closed_before_new_content_goes_up()
  -- And it needs no address of the account's.
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  at.answers = { ["GET /workers/subdomain"] = refusal(404, NONE) }
  at.requests = {}
  local ran = run(at, {}, (notes():gsub('"copies"', '"workers_dev":false,"copies"'):gsub("there", "you")))
  assert(ran.code == 0 and at:changes() == "POST /workers/scripts/api/subdomain\nPUT /workers/scripts/api", at:changes() .. ran.err)
end

local function test_a_worker_of_no_app_is_taken_over_and_one_of_another_is_not()
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  -- An older cosmic left no tag.
  at.tags["api"] = "null"
  local ran = run(at, {}, notes())
  assert(ran.code == 0 and ran.err == "~ worker/api: of the app notes from now on\n", ran.err)
  assert(run(at, {}, notes()).err == "= worker/api: as it is\n")
  local before = at:changes()
  ran = run(at, {}, (notes():gsub('"name":"notes","workers"', '"name":"other","workers"')))
  assert(ran.code == 5 and ran.err:find("is of the app notes", 1, true) ~= nil and at:changes() == before, ran.err)
end

local function test_another_worker_is_never_written_over()
  local ours = '[{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Program"}]'
  for bindings, tags in pairs({ ["[]"] = "null", ['[{"type":"durable_object_namespace","name":"PROGRAM","class_name":"Other"}]'] = "[]",
      ['[{"type":"kv_namespace","name":"PROGRAM"}]'] = '["mine"]' }) do
    local at = account()
    at.tags["site"], at.bindings["site"] = tags, bindings
    refused(at, run(at, {}, (HELLO:gsub('"name":"hello","program', '"name":"site","program'))), 5, "no app of cosmic made")
  end
  local at = account()
  at.tags["hello"], at.bindings["hello"] = '["cosmic-app=other"]', ours
  refused(at, run(at, {}, HELLO), 5, "of the app other")
  -- One from before there were tags is taken over, and the tags of others stay.
  at.tags["hello"] = '["mine"]'
  assert(run(at, {}, HELLO).code == 0)
  assert(table.concat(metadata_at(at).tags, " "):find("^cosmic%-app=hello mine$") ~= nil)
  -- Nor where Cloudflare does not say what is there.
  for path, answer in pairs({ ["GET /workers/scripts/hello/deployments"] = refusal(500, "no"),
      ["GET /workers/scripts/hello/subdomain"] = refusal(500, "no"), ["GET /workers/scripts"] = refusal(500, "no"), ["GET /workers/scripts/hello/versions/v2"] = took("{}") }) do
    local unsure = account({ [path] = answer })
    unsure.tags["hello"], unsure.bindings["hello"] = "[]", ours
    refused(unsure, run(unsure, {}, HELLO), 5, if answer.status == 500 then "HTTP 500" else "the version of hello" end)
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
  local sent: mut {remote.Request} = {}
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
  assert(run(other, {}, HELLO).code == 0)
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
  assert(ran.err == "= worker/api: as it is\n? worker/old: `--delete worker/old` deletes it, with all that it holds\n" ..
      "? d1/old: `--delete d1/old` deletes it, with all that it holds\n", ran.err)
  at.tags["other"], at.bindings["other"] = '["cosmic-app=other"]', "[]"
  kept({ "--delete", "worker/other" }, "is of the app other, not of notes")
  ran = run(at, { "--delete", "worker/old" }, notes())
  assert(ran.code == 0 and ran.out == "- worker/old: deleted\n" and at.requests[#at.requests]!.path == "/workers/scripts/old", ran.err)
  at.tags["old"] = nil
  ran = run(at, { "--delete", "d1/old" }, notes())
  assert(ran.code == 0 and at.requests[#at.requests]!.method .. at.requests[#at.requests]!.path == "DELETE/d1/database/d1-old", ran.err)
end

local function test_the_last_worker_can_go_too()
  local at = account()
  assert(run(at, {}, notes(), { KEY = "k" }).code == 0)
  local none = '{"name":"notes","workers":[]}'
  at.stores["kv/cache"] = nil
  at.stores["kv/my cache"] = "kv-cache"
  local ran = run(at, {}, none)
  assert(ran.code == 0 and ran.err:find("? kv/my cache: `--delete 'kv/my cache'` deletes it", 1, true) ~= nil, ran.err)
  assert(run(at, { "--delete", "worker/api" }, none).code == 0)
  at.tags["api"] = nil
  assert(run(at, { "--delete", "kv/my cache" }, none).code == 0)
  at.tags["site"], at.bindings["site"] = "null", "[]"
  local before = at:changes()
  ran = run(at, { "--delete", "worker/site" }, none)
  assert(ran.code == 5 and ran.err:find("is of no app, not of notes", 1, true) ~= nil and at:changes() == before, ran.err)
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
  refused(at, run(at, { "--secret", "KEY" }, notes(), { KEY = "" }), 5, "is not set here")
  refused(at, run(at, { "--secret", "OTHER" }, notes(), { OTHER = "x" }), 2, "the name of a secret of the app")
  local ran = run(at, { "--secret", "KEY=hidden" }, notes())
  refused(at, ran, 2, "the name of a secret of the app")
  assert(ran.err:find("hidden", 1, true) == nil, ran.err)
end

local function test_a_line_it_cannot_do_is_refused()
  local at = account()
  refused(at, run(at, { "cmd/a" }, notes()), 2, "it takes no words")
  refused(at, run(at, { "--near" }, notes()), 2, "no such option: --near")
  refused(at, run(at, { "--delete", "d1/a", "--plan" }, notes()), 2, "--delete goes alone")
  for _, what in ipairs({ "d1", "d1/", "r2/a", "worker/A" }) do
    refused(at, run(at, { "--delete", what }, notes()), 2, "--delete takes")
  end
  local helped = run(at, { "--help" }, notes())
  assert(helped.code == 0 and helped.out:find("--plan", 1, true) ~= nil and #at.requests == 0, helped.out)
  refused(at, run(at, {}, HELLO, { CLOUDFLARE_API_TOKEN = "" }), 5, "CLOUDFLARE_API_TOKEN is not set")
  refused(at, run(at, {}, HELLO, { CLOUDFLARE_ACCOUNT_ID = "../x" }), 5, "no account's id")
end

--- A test has no `cosmic` around it, as a program that `cosmic build` made has none.
local function test_a_built_program_does_not_start_itself_to_build()
  local world = deploy.world({})
  local none, why = world.build("cmd/hello", "hello")
  assert(none == nil and why:find("only `cosmic` carries", 1, true) ~= nil, why)
end

local function test_a_failure_says_what_failed()
  local at = account()
  local cut = run(at, { "--plan" }, HELLO, nil, nil, true)
  assert(cut.code == 5 and cut.err:find("standard output: no space left", 1, true) ~= nil, cut.err)
  refused(at, run(at, {}, HELLO, nil, true), 5, "hello: cmd/hello does not build")
  for path, asked in pairs({ ["/workers/scripts"] = "Workers Scripts", ["/d1/database?per_page=100&page=1"] = "D1", ["/storage/kv/namespaces?per_page=100&page=1"] = "Workers KV Storage" }) do
    local shut = account({ ["GET " .. path] = refusal(403, '{"errors":[{"code":10000,"message":"Authentication error"}]}') })
    refused(shut, run(shut, {}, notes(), { KEY = "k" }), 5, "Authentication error (10000); CLOUDFLARE_API_TOKEN must be a token that may edit " .. asked .. " ")
  end
  local homeless = "account's workers.dev subdomain: Cloudflare refused"
  for i, answer in ipairs({ refusal(404, NONE), took('{"result":{}}'), refusal(500, "") }) do
    local none = account({ ["GET /workers/subdomain"] = answer })
    refused(none, run(none, {}, HELLO), 5, if i == 3 then homeless else "no workers.dev subdomain: choose one" end)
  end
  local large = account({ ["PUT /workers/scripts/hello"] = refusal(413, '{"errors":[{"code":10027,"message":"too large"}]}') })
  local ran = run(large, {}, HELLO)
  assert(ran.code == 5 and ran.err:find("too large", 1, true) ~= nil and ran.out == "", ran.err)
  local shut = account({ ["POST /workers/scripts/hello/subdomain"] = refusal(500, "") })
  ran = run(shut, {}, HELLO)
  assert(ran.code == 5 and ran.err:find("is in place, but its address is not as the app says", 1, true) ~= nil, ran.err)
end
