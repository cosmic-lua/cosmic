--- [`Cloudflare.deploy`] against a stand-in for Cloudflare.
local Cloudflare = require("ci.cloudflare")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")

local record Listed
  hash: string
  size: integer
end
local record Manifest
  manifest: {string: Listed}
end
local MANIFEST <const> = Shape.record_of("Manifest")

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

--- Deploys to a Cloudflare that lacks the files `lacks` names, each asked for in a bucket of its own: whether it could, what it said, and each request.
local function deploy(lacks: {string}, answers?: {string: Http.Reply}): (boolean, string, {Cloudflare.Request})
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
        buckets[i] = '["' .. manifest[name]!.hash .. '"]'
      end
      return reply('{"success":true,"result":{"jwt":"session","buckets":[' .. table.concat(buckets, ",") .. "]}}"), ""
    elseif request.path:find("/assets/upload", 1, true) ~= nil then
      left = left - 1
      return if left == 0 then reply('{"result":{"jwt":"complete"}}', 201) else reply('{"result":{}}', 202) end, ""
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
  local put = requests[4]!.body
  assert(put:find('"jwt":"complete"', 1, true) ~= nil, put)
  assert(put:find('"_redirects":"/ /index.html 200\\n"', 1, true) ~= nil and put:find('"_headers":"/*\\n  A: b\\n"', 1, true) ~= nil, put)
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

local function test_a_refusal_leaves_the_site_as_it_is()
  local ok, said, requests = deploy({ "/index.html" }, { ["/workers/assets/upload?base64=true"] = reply('{"errors":[{"code":7}]}', 401) })
  assert(not ok and said:find("upload?base64=true: HTTP 401: ", 1, true) ~= nil and #requests == 2, said)
end
