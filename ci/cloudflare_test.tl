--- [`Cloudflare.deploy`] against a stand-in for Cloudflare.
local Cloudflare = require("ci.cloudflare")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "desktop/store/", letters = "r" } } }

local record Listed
  hash: string
  size: integer
end
local record Manifest
  manifest: {string: Listed}
end
local MANIFEST <const> = Shape.record_of("Manifest")

local record Rules
  html_handling: string
  not_found_handling: string
  _headers: string
  _redirects: string
end
local record Assets
  jwt: string
  config: Rules
end
local record Put
  compatibility_date: string
  assets: Assets
end
local PUT <const> = Shape.record_of("Put")

--- A site of three files and its rules, and the path of its wrangler.json.
local function site(): string
  local dir = assert(Fs.mkdtemp("cosmic-cloudflare-test-"))
  assert(Fs.mkdirs(dir .. "/out/v1"))
  for name, text in pairs({ ["index.html"] = "<p>hi", ["v1/app.js"] = "run()", ["v1/same.txt"] = "run()",
      ["_headers"] = "/*\n  A: b\n", ["_redirects"] = "/ /index.html 200\n" }) do
    assert(Fs.write(dir .. "/out/" .. name, text))
  end
  assert(Fs.write(dir .. "/wrangler.json", '{"name":"trial","compatibility_date":"2026-12-01","workers_dev":true,' ..
      '"assets":{"directory":"out","html_handling":"none","not_found_handling":"none"}}'))
  return dir .. "/wrangler.json"
end

local function reply(body: string, status?: integer): Http.Reply
  return { status = status or 200, headers = {}, body = body }
end

--- Deploys to a Cloudflare that lacks the files `lacks` names, each in a bucket of its own but where a space joins them: whether it could, what it said, and each request.
--- With `silent`, it never says that all is there.
local function deploy(lacks: {string}, answers?: {string: Http.Reply}, silent?: boolean): (boolean, string, {Cloudflare.Request})
  local requests: mut {Cloudflare.Request} = {}
  local left = #lacks
  local function send(request: Cloudflare.Request): Http.Reply?, string
    requests[#requests + 1] = request
    local given = answers and answers[request.path]
    if given ~= nil then return given, "" end
    if request.path:find("assets-upload-session", 1, true) ~= nil then
      local manifest = assert(MANIFEST:decode_into(request.body)).manifest
      local buckets: mut {string} = {}
      for i, name in ipairs(lacks) do
        buckets[i] = "[" .. name:gsub("%S+", function(one: string): string
          return '"' .. manifest[one]!.hash .. '"'
        end):gsub(" ", ",") .. "]"
      end
      return reply('{"success":true,"result":{"jwt":"session","buckets":[' .. table.concat(buckets, ",") .. "]}}"), ""
    elseif request.path:find("/assets/upload", 1, true) ~= nil then
      left = left - 1
      return if left == 0 and not (silent == true) then reply('{"result":{"jwt":"complete"}}', 201) else reply('{"result":{}}', 202) end, ""
    end
    return reply('{"success":true,"result":{}}'), ""
  end
  local ok, said = pcall(Cloudflare.deploy, { send = send, token = "secret", config = site() })
  return ok, tostring(said), requests
end

local function test_only_what_is_missing_goes_up_and_then_the_site()
  local ok, said, requests = deploy({ "/index.html", "/v1/app.js" })
  assert(ok and said == "trial: 3 files, 2 of them sent", said)
  local paths: mut {string} = {}
  for i, request in ipairs(requests) do
    paths[i] = request.method .. " " .. request.path .. " " .. request.token
  end
  assert(table.concat(paths, "\n") == [[
POST /workers/scripts/trial/assets-upload-session secret
POST /workers/assets/upload?base64=true session
POST /workers/assets/upload?base64=true session
PUT /workers/scripts/trial secret
POST /workers/scripts/trial/subdomain secret]], table.concat(paths, "\n"))
  -- The rules are no files of the site.
  assert(requests[1]!.body:find("_headers", 1, true) == nil and requests[1]!.body:find("_redirects", 1, true) == nil, requests[1]!.body)
  assert(requests[2]!.body:find("Content-Type: text/html; charset=utf-8\r\n\r\nPHA+aGk=\r\n", 1, true) ~= nil, requests[2]!.body)
  local manifest = assert(MANIFEST:decode_into(requests[1]!.body)).manifest
  assert(manifest["/index.html"]!.size == 5 and manifest["/v1/app.js"]!.size == 5, requests[1]!.body)
  local put = assert(PUT:decode_into((assert(requests[4]!.body:match("\r\n\r\n(.*)\r\n%-%-cosmic")))))
  local config = put.assets.config
  assert(put.compatibility_date == "2026-12-01" and put.assets.jwt == "complete" and config.html_handling == "none" and
      config.not_found_handling == "none" and config._headers == "/*\n  A: b\n" and config._redirects == "/ /index.html 200\n", requests[4]!.body)
  assert(requests[5]!.body:find('"enabled":true', 1, true) ~= nil and requests[5]!.body:find('"previews_enabled":false', 1, true) ~= nil, requests[5]!.body)
end

--- Two files of the same bytes and another type are two there.
local function test_a_file_is_told_apart_by_its_type_too()
  local _, _, requests = deploy({})
  local manifest = assert(MANIFEST:decode_into(requests[1]!.body)).manifest
  assert(manifest["/v1/app.js"]!.hash ~= manifest["/v1/same.txt"]!.hash)
end

local function test_with_nothing_to_send_the_first_token_makes_the_site()
  local ok, said, requests = deploy({})
  assert(ok and said == "trial: 3 files, 0 of them sent" and #requests == 3, said)
  assert(requests[2]!.body:find('"jwt":"session"', 1, true) ~= nil, requests[2]!.body)
end

local function test_a_bucket_may_hold_several_files()
  local ok, said, requests = deploy({ "/index.html /v1/app.js" })
  assert(ok and said == "trial: 3 files, 2 of them sent", said)
  local body = requests[2]!.body
  assert(body:find("PHA+aGk=", 1, true) ~= nil and body:find("cnVuKCk=", 1, true) ~= nil, body)
end

local function test_a_refusal_leaves_the_site_as_it_is()
  local ok, said, requests = deploy({ "/index.html" }, { ["/workers/assets/upload?base64=true"] = reply('{"errors":[{"code":7}]}', 401) })
  assert(not ok and said:find("upload?base64=true: HTTP 401: ", 1, true) ~= nil and #requests == 2, said)
end

--- A site is made only once Cloudflare says that it has every file.
local function test_a_site_with_a_file_missing_is_not_made()
  local ok, said, requests = deploy({ "/index.html", "/v1/app.js" }, nil, true)
  assert(not ok and said:find("did not say that every file is there", 1, true) ~= nil and #requests == 3, said)
end

local function test_a_file_too_large_goes_nowhere()
  local config = site()
  assert(Fs.write(Fs.dirname(config) .. "/out/v1/large.bin", string.rep("x", 25 * 1024 * 1024 + 1)))
  local asked = 0
  local ok, said = pcall(Cloudflare.deploy, { token = "secret", config = config, send = function(_: Cloudflare.Request): Http.Reply?, string
    asked = asked + 1
    return nil, "no network"
  end })
  assert(not ok and tostring(said):find("v1/large.bin has 26214401 bytes", 1, true) ~= nil and asked == 0, tostring(said))
end

--- Code goes up with what it is bound to, and Cloudflare is told to keep its secrets.
local function test_the_store_goes_up_whole_and_keeps_its_secrets()
  local requests: mut {Cloudflare.Request} = {}
  local said = Cloudflare.deploy({ token = "secret", config = "desktop/store/wrangler.json", send = function(request: Cloudflare.Request): Http.Reply?, string
    requests[#requests + 1] = request
    return reply('{"success":true,"result":{}}'), ""
  end })
  assert(said:find("^cosmic%-store: %d+ bytes of code$") ~= nil and #requests == 2, said)
  local put = requests[1]!
  assert(put.method == "PUT" and put.path == "/workers/scripts/cosmic-store" and requests[2]!.path == "/workers/scripts/cosmic-store/subdomain")
  for _, part in ipairs({ '"main_module":"server.js"', '"keep_bindings":["secret_text"]', '"class_name":"Box"', '"class_name":"Invites"', '"type":"ratelimit"',
      '"namespace_id":"6801"', '"limit":600', 'name="server.js"; filename="server.js"\r\nContent-Type: application/javascript+module\r\n\r\n' ..
        assert(Fs.read("desktop/store/server.js")) }) do
    assert(put.body:find(part, 1, true) ~= nil, part:sub(1, 200))
  end
  -- A migration that it had already would be refused.
  assert(put.body:find('"migrations"', 1, true) == nil)
end
