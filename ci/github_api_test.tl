local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local TestSupport = require("ci.test_support")

local record Created
  id: integer
end
local CREATED <const> = Shape.record_of("Created")

--- A count a closure adds to, and a flag it raises.
local record Tally
  mut value: integer
end
local record Flag
  mut value: boolean
end

--- A release the API is asked to make.
local record NewRelease
  tag_name: string
  draft: boolean
end

--- What a download hook was given.
local record Captured
  mut options?: Http.Options
end

-- The live client's transport runs over [`cosmic.http`]'s `script`, whose
-- connections are socket pairs: no network is reached.

local token <const> = "tok-123"

--- A whole reply: a status line, `head`'s header lines, and `body`.
local reply <const> = TestSupport.reply

--- The live client over a plain-HTTP API (a script cannot finish a TLS
--- handshake), `script` replying to its calls in order; `sent` collects
--- what each `send` wrote.
local function live(script: {{string}}, env?: {string:string},
                    download?: function(url: string, path: string, opts?: Http.Options): (true) | (false, Failure)): GithubApi.Client, {string}
  local sent: mut {string} = {}
  local given: mut {string:string} = {}
  for name, value in pairs(env or {}) do
    given[name] = value
  end
  if given["GH_TOKEN"] == nil then given["GH_TOKEN"] = token end
  if given["GITHUB_API_URL"] == nil then given["GITHUB_API_URL"] = "http://api.test/" end
  local client, why = GithubApi.live(given, { script = script, download = download,
    sent = function(text: string) sent[#sent + 1] = text end })
  assert(client ~= nil, why)
  return client, sent
end

local has = TestSupport.must_hold

local function test_a_get_sends_the_token_and_the_headers_github_requires()
  local client, sent = live({ { reply("200 OK", "", '{"a":1}') } })
  local body, why = GithubApi.get(client, "repos/o/r/actions/runs?status=completed&per_page=2")
  assert(body == '{"a":1}', why)
  assert(#sent == 1)
  assert(assert(sent[1]):find("GET /repos/o/r/actions/runs?status=completed&per_page=2 HTTP/1.1\r\n", 1, true) == 1, sent[1])
  has(assert(sent[1]), "\r\nHost: api.test\r\n")
  has(assert(sent[1]), "\r\nAuthorization: Bearer " .. token .. "\r\n")
  has(assert(sent[1]), "\r\nAccept: application/vnd.github+json\r\n")
  has(assert(sent[1]), "\r\nX-GitHub-Api-Version: 2022-11-28\r\n")
  has(assert(sent[1]), "\r\nUser-Agent: cosmic-ci\r\n")
end

local function test_the_token_is_read_from_gh_token_then_github_token()
  local client, sent = live({ { reply("200 OK", "", "{}") } }, { GH_TOKEN = "", GITHUB_TOKEN = "second" })
  assert(GithubApi.get(client, "x"))
  has(assert(sent[1]), "Authorization: Bearer second\r\n")
  client, sent = live({ { reply("200 OK", "", "{}") } }, { GH_TOKEN = "first", GITHUB_TOKEN = "second" })
  assert(GithubApi.get(client, "x"))
  has(assert(sent[1]), "Authorization: Bearer first\r\n")
end

local function test_there_is_no_client_without_a_token()
  local client, why = GithubApi.live({})
  assert(client == nil and why:find("GH_TOKEN or GITHUB_TOKEN", 1, true) ~= nil, tostring(why))
  client, why = GithubApi.live({ GH_TOKEN = "", GITHUB_TOKEN = "" })
  assert(client == nil, "an empty token was taken")
  client, why = GithubApi.live({ GH_TOKEN = token, GITHUB_API_URL = "not a url" })
  assert(client == nil and why:find("GITHUB_API_URL", 1, true) ~= nil, tostring(why))
end

local function test_the_api_is_github_by_default_and_named_by_github_api_url()
  local client = assert(GithubApi.live({ GH_TOKEN = token }))
  assert(client.base == "https://api.github.com", client.base)
  client = assert(GithubApi.live({ GH_TOKEN = token, GITHUB_API_URL = "https://ghe.test/api/v3//" }))
  assert(client.base == "https://ghe.test/api/v3", client.base)
end

local function test_a_status_outside_2xx_is_an_error_naming_the_request_and_githubs_message()
  local client = live({ { reply("404 Not Found", "", '{"message":"Not Found","status":"404"}') },
    { reply("500 Internal Server Error", "", "<html>oops</html>") },
    { reply("302 Found", "Location: http://elsewhere.test/\r\n") } })
  local body, why = GithubApi.get(client, "repos/o/r/missing")
  assert(body == nil and why == "GET repos/o/r/missing: HTTP 404: Not Found", why)
  body, why = GithubApi.get(client, "repos/o/r/x")
  assert(body == nil and why == "GET repos/o/r/x: HTTP 500", why)
  -- The API's own redirect is not followed with the token.
  body, why = GithubApi.get(client, "repos/o/r/y")
  assert(body == nil and why == "GET repos/o/r/y: HTTP 302", why)
end

local function test_a_request_that_gets_no_answer_fails_naming_the_path()
  local client = live({})
  local body, why = GithubApi.get(client, "repos/o/r")
  assert(body == nil and why:find("GET repos/o/r: ", 1, true) == 1, tostring(why))
end

local function test_the_token_goes_to_no_other_origin()
  local client, sent = live({ { reply("200 OK", "", "{}") } })
  for _, url in ipairs({ "http://other.test/repos/o/r", "http://api.test:8080/x", "https://api.test/x" }) do
    local answered, why = client.send({ method = "GET", url = url, headers = {} })
    assert(answered == nil and why:find("refusing to send the token", 1, true) ~= nil, url .. ": " .. tostring(why))
  end
  assert(#sent == 0)
end

local function test_a_body_is_sent_whole_with_its_content_type()
  local client, sent = live({ { reply("201 Created", "", "{}") } })
  local answered, why = client.send({ method = "POST", url = client.base .. "/repos/o/r/git/refs",
    headers = { ["Content-Type"] = "application/json" }, body = '{"ref":"r"}' })
  assert(answered ~= nil and answered.status == 201, why)
  has(assert(sent[1]), "POST /repos/o/r/git/refs HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nContent-Type: application/json\r\n")
  has(assert(sent[1]), '\r\n\r\n{"ref":"r"}')
  assert(not assert(sent[1]):find("Expect:", 1, true), sent[1])
end

--- A download asks the API with the token, takes its redirect by hand and
--- fetches the redirect's URL, which [`Http.download`] is handed without
--- one.
local function test_a_download_fetches_the_redirect_without_the_token(tmp: string)
  local urls: mut {string} = {}
  local captured: Captured = {}
  local client, sent = live({ { reply("302 Found", "Location: https://blob.test/signed?sig=abc\r\n") }, {} }, nil,
    function(url: string, path: string, opts?: Http.Options): (true) | (false, Failure)
      urls[#urls + 1] = url
      captured.options = opts
      assert(Fs.write(path, "zip bytes"))
      return true
    end)
  local ok, why = GithubApi.download(client, "repos/o/r/actions/artifacts/7/zip", tmp .. "/a.zip")
  assert(ok, why)
  has(assert(sent[1]), "GET /repos/o/r/actions/artifacts/7/zip HTTP/1.1\r\n")
  has(assert(sent[1]), "Authorization: Bearer " .. token)
  assert(#urls == 1 and urls[1] == "https://blob.test/signed?sig=abc", table.concat(urls, " "))
  assert(assert(Fs.read(tmp .. "/a.zip")) == "zip bytes")
  local options = assert(captured.options)
  for name in pairs(options.headers or {}) do
    assert(name:lower() ~= "authorization", "the token went to the redirect's host")
  end
  local protocols = options.redirect_protocols
  assert(protocols ~= nil and #protocols == 1 and protocols[1] == "https", "a redirect may leave https")
  assert(options.follow ~= false and (options.max_redirects or 0) <= 3)
end

local function test_a_download_refuses_a_location_that_is_not_https(tmp: string)
  local fetched: Flag = { value = false }
  local client = live({
    { reply("302 Found", "Location: http://blob.test/x\r\n") },
    { reply("302 Found", "Location: /relative\r\n") },
    { reply("302 Found", "") },
    { reply("200 OK", "", "inline") },
  }, nil, function(_url: string, _path: string, _opts?: Http.Options): (true) | (false, Failure)
    fetched.value = true
    return false, Failure.new("no network in this test")
  end)
  for i = 1, 4 do
    local ok, why = GithubApi.download(client, "repos/o/r/z" .. tostring(i), tmp .. "/z")
    assert(not ok and why:find("GET repos/o/r/z" .. tostring(i) .. ": ", 1, true) == 1, tostring(why))
  end
  assert(not fetched.value, "a URL was fetched")
  assert(assert(Fs.status(tmp .. "/z")).exists ~= true)
end

local function test_a_download_reports_the_apis_refusal_and_the_fetchs_failure(tmp: string)
  local client = live({ { reply("404 Not Found", "", '{"message":"Not Found"}') },
    { reply("410 Gone", "", '{"message":"Artifact has expired"}') } })
  local ok, why = GithubApi.download(client, "repos/o/r/artifacts/1/zip", tmp .. "/z")
  assert(not ok and why == "GET repos/o/r/artifacts/1/zip: HTTP 404: Not Found", why)
  ok, why = GithubApi.download(client, "repos/o/r/artifacts/2/zip", tmp .. "/z")
  assert(not ok and why == "GET repos/o/r/artifacts/2/zip: HTTP 410: Artifact has expired", why)
  local classical: boolean? = nil
  local failing = assert(GithubApi.live({ GH_TOKEN = token, GITHUB_API_URL = "http://api.test" },
    { script = { { reply("302 Found", "Location: https://blob.test/signed?sig=abc\r\n") },
      { reply("403 Forbidden", "", "expired") } },
      download = function(_url: string, _path: string, opts?: Http.Options): (true) | (false, Failure)
        if opts ~= nil then classical = opts.classical end
        return false, Failure.coded("https://blob.test/signed?sig=abc: HTTP 403", 403)
      end }))
  ok, why = GithubApi.download(failing, "repos/o/r/artifacts/3/zip", tmp .. "/z")
  -- The signed URL stays out of the message.
  assert(not ok and why == "GET repos/o/r/artifacts/3/zip: HTTP 403", why)
  -- GitHub's hosts may offer no hybrid ML-KEM key exchange, so the download takes a classical one too.
  assert(classical == true, "the download does not allow a classical key exchange")
end

--- Origins compare by scheme, host and port, a default port being the
--- scheme's: a look-alike never gets the token.
local function test_origins_are_compared_by_scheme_host_and_port()
  local client, sent = live({ { reply("200 OK", "", "{}") }, { reply("200 OK", "", "{}") } },
    { GITHUB_API_URL = "http://api.test:80" })
  -- The same origin written with and without its default port, in any case.
  for _, url in ipairs({ "http://api.test/a", "http://API.test:80/a" }) do
    local answered, why = client.send({ method = "GET", url = url, headers = {} })
    assert(answered ~= nil, url .. ": " .. tostring(why))
  end
  assert(#sent == 2)
  for _, url in ipairs({ "http://api.test:81/a", "https://api.test:80/a",
      "http://api.test.evil.test/a", "http://api.test@evil.test/a", "http://[::1]/a" }) do
    local answered, why = client.send({ method = "GET", url = url, headers = {} })
    assert(answered == nil and why:find("refusing", 1, true) ~= nil, url .. ": " .. tostring(why))
  end
  assert(#sent == 2)
end

--- A request, a download's included, is refused where the client's base is
--- not the origin its token belongs to.
local function test_a_client_whose_base_is_another_origin_sends_nothing(tmp: string)
  local client, sent = live({ { reply("200 OK", "", "{}") } })
  client.base = "http://other.test"
  local body, why = GithubApi.get(client, "repos/o/r")
  assert(body == nil and why:find("refusing to send the token", 1, true) ~= nil, tostring(why))
  local ok, trouble = GithubApi.download(client, "repos/o/r/zip", tmp .. "/z")
  assert(not ok and trouble:find("refusing to send the token", 1, true) ~= nil, tostring(trouble))
  assert(#sent == 0)
end

local function test_a_json_body_is_sent_whole_by_any_method()
  local client, sent = live({ { reply("201 Created", "", '{"id":9}') }, { reply("200 OK", "", '{"id":9}') } })
  local new_release: NewRelease = { tag_name = "t", draft = true }
  local made, why = GithubApi.request(client, "POST", "repos/o/r/releases", new_release)
  assert(made ~= nil and made.status == 201, why)
  local patched = GithubApi.request(client, "PATCH", "repos/o/r/releases/9", { draft = false })
  assert(patched ~= nil and patched.status == 200)
  has(assert(sent[1]), "POST /repos/o/r/releases HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nContent-Type: application/json\r\n")
  has(assert(sent[1]), "\r\nAuthorization: Bearer " .. token .. "\r\n")
  has(assert(sent[1]), '\r\n\r\n{"draft":true,"tag_name":"t"}')
  has(assert(sent[2]), "PATCH /repos/o/r/releases/9 HTTP/1.1\r\n")
  has(assert(sent[2]), '\r\n\r\n{"draft":false}')
  assert(not assert(sent[1]):find("Expect:", 1, true) and not assert(sent[2]):find("Expect:", 1, true))
end

local function test_a_request_answers_a_refusal_and_reports_no_answer()
  local client = live({ { reply("403 Forbidden", "", '{"message":"Resource not accessible by integration"}') } })
  local refused = GithubApi.request(client, "POST", "repos/o/r/git/refs", { ref = "r" })
  assert(refused ~= nil and refused.status == 403 and refused.body:find("not accessible", 1, true) ~= nil)
  local none, why = GithubApi.request(client, "POST", "repos/o/r/git/refs", { ref = "r" })
  assert(none == nil and why:find("POST repos/o/r/git/refs: ", 1, true) == 1, tostring(why))
end

local function test_an_object_is_the_decoded_answer_or_why_not()
  local client = live({ { reply("201 Created", "", '{"id":9}') },
    { reply("422 Unprocessable Entity", "", '{"message":"Validation Failed"}') },
    { reply("200 OK", "", "[1]") } })
  local text, why = GithubApi.object(client, "POST", "repos/o/r/releases", { tag_name = "t" })
  assert(text ~= nil, why)
  assert(assert(CREATED:decode_into(text)).id == 9)
  local refused_text: string?
  refused_text, why = GithubApi.object(client, "POST", "repos/o/r/releases", { tag_name = "t" })
  assert(refused_text == nil and why == "POST repos/o/r/releases: HTTP 422: Validation Failed", why)
  refused_text, why = GithubApi.object(client, "GET", "repos/o/r/releases/1")
  assert(refused_text == nil and why:find("GET repos/o/r/releases/1: no JSON object", 1, true) == 1, why)
end

local function test_a_download_asks_for_the_bytes_where_told_to(tmp: string)
  local client, sent = live({ { reply("302 Found", "Location: https://blob.test/signed\r\n") }, {} }, nil,
    function(_url: string, path: string, _opts?: Http.Options): (true) | (false, Failure)
      assert(Fs.write(path, "asset bytes"))
      return true
    end)
  local ok, why = GithubApi.download(client, "repos/o/r/releases/assets/5", tmp .. "/a", "application/octet-stream")
  assert(ok, why)
  has(assert(sent[1]), "GET /repos/o/r/releases/assets/5 HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nAccept: application/octet-stream\r\n")
  assert(not assert(sent[1]):find("vnd.github", 1, true), sent[1])
  assert(assert(Fs.read(tmp .. "/a")) == "asset bytes")
end

--- A client made by hand without an upload origin refuses an upload
--- before it sends anything.
local function test_a_client_without_an_upload_origin_uploads_nothing()
  local sent: Tally = { value = 0 }
  local client: GithubApi.Client = { base = "http://api.test",
    fetch = function(_url: string, _path: string): boolean, string return false, "no download" end,
    send = function(_request: GithubApi.Request): GithubApi.Reply?, string
      sent.value = sent.value + 1
      return { status = 201, headers = {}, body = "" }, ""
    end }
  local ok, why = GithubApi.upload(client, "http://api.test/repos/o/r/releases/1/assets{?name}", "x", "b")
  assert(not ok and why:find("no upload origin", 1, true) ~= nil, why)
  assert(sent.value == 0)
end

local function test_the_upload_origin_follows_the_api()
  local function uploads(url: string): string, string
    local client = assert(GithubApi.live({ GH_TOKEN = token, GITHUB_API_URL = url }))
    return assert(client.upload_origin), assert(client.upload_path)
  end
  local origin, path = uploads("https://api.github.com")
  assert(origin == "https://uploads.github.com:443" and path == "", origin .. path)
  origin, path = uploads("https://api.octo.ghe.com/")
  assert(origin == "https://uploads.octo.ghe.com:443" and path == "", origin .. path)
  -- An Enterprise Server serves its uploads itself.
  origin, path = uploads("https://ghe.test/api/v3")
  assert(origin == "https://ghe.test:443" and path == "/api/uploads", origin .. path)
  origin, path = uploads("http://api.test:8080")
  assert(origin == "http://uploads.test:8080" and path == "", origin .. path)
end

local release_assets <const> = "http://uploads.test/repos/o/r/releases/5/assets"

local function test_an_upload_sends_the_bytes_to_the_upload_origin_with_the_token()
  local client, sent = live({ { reply("201 Created", "", '{"id":1,"name":"a b","state":"uploaded"}') } })
  -- The size of a real asset: the script holds its reply until the
  -- request is whole, so the body is sent and recorded on every leg,
  -- macOS's small socket buffer too.
  local bytes = "\0\1binary\255" .. string.rep("x", 3 * 1024 * 1024)
  local ok, why = GithubApi.upload(client, release_assets .. "{?name,label}", "a b", bytes)
  assert(ok, why)
  assert(#sent == 1)
  has(assert(sent[1]), "POST /repos/o/r/releases/5/assets?name=a%20b HTTP/1.1\r\n")
  has(assert(sent[1]), "\r\nHost: uploads.test\r\n")
  has(assert(sent[1]), "\r\nAuthorization: Bearer " .. token .. "\r\n")
  has(assert(sent[1]), "\r\nContent-Type: application/octet-stream\r\n")
  has(assert(sent[1]), "\r\nContent-Length: " .. tostring(#bytes) .. "\r\n")
  has(assert(sent[1]), "\r\n\r\n" .. bytes)
  assert(not assert(sent[1]):find("Expect:", 1, true), "an Expect header was sent")
end

local function test_an_upload_goes_to_no_other_origin_or_path()
  local client, sent = live({})
  for _, url in ipairs({ "http://api.test/repos/o/r/releases/5/assets",
      "http://other.test/repos/o/r/releases/5/assets",
      "https://uploads.test/repos/o/r/releases/5/assets",
      "http://uploads.test:8080/repos/o/r/releases/5/assets",
      "http://uploads.test.evil.test/repos/o/r/releases/5/assets",
      "http://u:p@uploads.test/repos/o/r/releases/5/assets",
      "http://uploads.test@evil.test/repos/o/r/releases/5/assets",
      release_assets .. "?name=x", release_assets .. "#x",
      "http://uploads.test/repos/o/r/releases/x/assets",
      "http://uploads.test/api/uploads/repos/o/r/releases/5/assets",
      "http://uploads.test/repos/o/r/releases/5/assets/6",
      "http://uploads.test/repos/../r/releases/5/assets",
      "http://uploads.test/repos/o/%2E%2e/releases/5/assets",
      "http://uploads.test/repos/./r/releases/5/assets",
      "http://uploads.test/x/repos/o/r/releases/5/assets", "not a url", "" }) do
    local ok, why = GithubApi.upload(client, url, "cosmic", "bytes")
    assert(not ok and why:find("upload", 1, true) ~= nil, url .. ": " .. tostring(why))
  end
  local ok, why = GithubApi.upload(client, release_assets, "", "bytes")
  assert(not ok and why:find("no asset name", 1, true) ~= nil, tostring(why))
  assert(#sent == 0, "something was sent")
end

--- An Enterprise Server's uploads are under /api/uploads on its own host.
local function test_an_enterprise_servers_upload_path_is_its_own()
  local client, sent = live({ { reply("201 Created", "", "{}") } },
    { GITHUB_API_URL = "http://ghe.test/api/v3" })
  local ok, why = GithubApi.upload(client, "http://ghe.test/api/uploads/repos/o/r/releases/5/assets{?name}",
    "cosmic", "b")
  assert(ok, why)
  has(assert(sent[1]), "POST /api/uploads/repos/o/r/releases/5/assets?name=cosmic HTTP/1.1\r\n")
  ok = GithubApi.upload(client, "http://ghe.test/repos/o/r/releases/5/assets", "cosmic", "b")
  assert(not ok)
  assert(#sent == 1)
end

local function test_an_upload_fails_naming_githubs_refusal()
  local client = live({
    { reply("422 Unprocessable Entity", "", '{"message":"Validation Failed","errors":[{"code":"already_exists"}]}') },
    { reply("500 Internal Server Error", "", "oops") },
    { reply("302 Found", "Location: http://elsewhere.test/\r\n") } })
  local ok, why = GithubApi.upload(client, release_assets, "cosmic", "b")
  assert(not ok and why == "POST /repos/o/r/releases/5/assets (cosmic): HTTP 422: Validation Failed " ..
      "(the release holds an asset of that name)", why)
  ok, why = GithubApi.upload(client, release_assets, "cosmic", "b")
  assert(not ok and why == "POST /repos/o/r/releases/5/assets (cosmic): HTTP 500", why)
  ok, why = GithubApi.upload(client, release_assets, "cosmic", "b")
  assert(not ok and why:find("HTTP 302", 1, true) ~= nil, why)
  ok, why = GithubApi.upload(client, release_assets, "cosmic", "b")
  assert(not ok and why:find("POST /repos/o/r/releases/5/assets (cosmic): ", 1, true) == 1, why)
end

--- The upload origin takes the token only for an upload: a request to it
--- that is not one, and a page's next link to it, never do.
local function test_the_upload_origin_takes_the_token_for_uploads_alone()
  local client, sent = live({})
  local answered, why = client.send({ method = "GET", url = release_assets, headers = {} })
  assert(answered == nil and why:find("refusing to send the token", 1, true) ~= nil, tostring(why))
  answered, why = client.send({ method = "POST", url = "http://other.test/x", headers = {},
    upload = true })
  assert(answered == nil and why:find("refusing to send the token", 1, true) ~= nil, tostring(why))
  assert(#sent == 0)
end

local function test_the_upload_origin_takes_the_token_only_for_a_release_s_assets()
  local client, sent = live({})
  for _, path in ipairs({ "/", "/repos/o/r/releases", "/repos/o/r/contents/x",
      "/repos/o/../releases/5/assets" }) do
    local answered, why = client.send({ method = "POST", url = "http://uploads.test" .. path,
      headers = {}, body = "b", upload = true })
    assert(answered == nil and why:find("refusing to send the token", 1, true) ~= nil, path .. ": " .. tostring(why))
  end
  assert(#sent == 0)
end

local function test_an_upload_sets_the_type_it_is_given()
  local client, sent = live({ { reply("201 Created", "", "{}") } })
  assert(GithubApi.upload(client, release_assets, "source.json", "{}", "application/json"))
  has(assert(sent[1]), "\r\nContent-Type: application/json\r\n")
  assert(not assert(sent[1]):find("octet-stream", 1, true), sent[1])
end

--- Asked for as bytes, the API may respond with them, not a redirect.
local function test_a_download_takes_the_bytes_when_the_api_answers_with_them(tmp: string)
  local client, sent = live({ { reply("200 OK", "Content-Type: application/octet-stream\r\n", "\0asset\255") } })
  local ok, why = GithubApi.download(client, "repos/o/r/releases/assets/5", tmp .. "/a",
    "application/octet-stream")
  assert(ok, why)
  has(assert(sent[1]), "\r\nAccept: application/octet-stream\r\n")
  assert(assert(Fs.read(tmp .. "/a")) == "\0asset\255")
  -- Without that ask a 200 is no file.
  client = live({ { reply("200 OK", "", "x") } })
  ok, why = GithubApi.download(client, "repos/o/r/z", tmp .. "/b")
  assert(not ok and why:find("no redirect to a file", 1, true) ~= nil, tostring(why))
  assert(assert(Fs.status(tmp .. "/b")).exists ~= true)
end

--- A client whose `send` returns each page after `cost_ns` of a clock
--- the test steps, recording the timeout each request was given.
local function stepped(pages: integer, cost_ns: integer): GithubApi.Client, {integer}
  local clock: Tally = { value = 0 }
  local timeouts: mut {integer} = {}
  local function send(request: GithubApi.Request): GithubApi.Reply?, string
    table.insert(timeouts, (assert(request.timeout_ns)))
    clock.value = clock.value + cost_ns
    local number = #timeouts
    local head: mut {string: string} = {}
    if number < pages then
      head["link"] = '<http://api.test/next' .. tostring(number) .. '>; rel="next"'
    end
    return { status = 200, headers = head, body = "[]" }, ""
  end
  return { send = send, fetch = function(_url: string, _path: string): boolean, string
    return false, "no download"
  end,
    base = "http://api.test",
    now_ns = function(): integer return clock.value end }, timeouts
end

--- A listing returns every page, each fetched where the `Link` header of
--- the one before names it, however the header is written.
local function test_a_listing_follows_the_link_header_to_every_page()
  local client, sent = live({
    { reply("200 OK", 'Link: <http://api.test/repos/o/r/actions/caches?page=2>; rel="next", ' ..
        '<http://api.test/repos/o/r/actions/caches?page=3>; rel="last"\r\n', '{"id":1}') },
    { reply("200 OK", 'link: <http://api.test/repos/o/r/actions/caches?page=3>; rel="prev"; x="y", ' ..
        '<http://api.test/repos/o/r/actions/caches?page=3>;rel=next\r\n', '{"id":2}') },
    { reply("200 OK", 'Link: <http://api.test/repos/o/r/actions/caches?page=1>; rel="first"\r\n', '{"id":3}') },
  })
  local pages, why = GithubApi.pages(client, "repos/o/r/actions/caches?per_page=1")
  assert(pages ~= nil, why)
  assert(table.concat(pages, " ") == '{"id":1} {"id":2} {"id":3}', table.concat(pages, " "))
  assert(#sent == 3)
  has(assert(sent[1]), "GET /repos/o/r/actions/caches?per_page=1 HTTP/1.1\r\n")
  has(assert(sent[2]), "GET /repos/o/r/actions/caches?page=2 HTTP/1.1\r\n")
  has(assert(sent[3]), "GET /repos/o/r/actions/caches?page=3 HTTP/1.1\r\n")
end

--- A listing whose next page is on another origin fails, and the token
--- goes nowhere but the API.
local function test_a_next_link_to_another_origin_fails_the_listing()
  local client, sent = live({
    { reply("200 OK", 'Link: <http://evil.test/steal>; rel="next"\r\n', "{}") },
    { reply("200 OK", "", "{}") },
  })
  local pages, why = GithubApi.pages(client, "repos/o/r/actions/caches")
  assert(pages == nil and why:find("refusing to send the token to", 1, true) ~= nil and
      why:find("page 2", 1, true) ~= nil, tostring(why))
  assert(#sent == 1, "the token was sent on")
end

--- A next link that names a page already fetched fails the listing at once.
local function test_a_next_link_that_repeats_a_page_fails_the_listing()
  local loop = 'Link: <http://api.test/repos/o/r/actions/caches?page=2>; rel="next"\r\n'
  local client, sent = live({ { reply("200 OK", loop, "{}") }, { reply("200 OK", loop, "{}") },
    { reply("200 OK", loop, "{}") } })
  local pages, why = GithubApi.pages(client, "repos/o/r/actions/caches")
  assert(pages == nil and why:find("repeats", 1, true) ~= nil, tostring(why))
  assert(#sent == 2, "the loop was followed")
end

--- A listing the API refuses, or answers with no JSON, fails naming the
--- request.
local function test_a_listing_that_fails_names_the_request()
  local client = live({ { reply("500 Internal Server Error", "", "") }, { reply("200 OK", "", "not json") } })
  local pages, why = GithubApi.pages(client, "x/broken")
  assert(pages == nil and why == "GET x/broken: HTTP 500", tostring(why))
  pages, why = GithubApi.pages(client, "x/junk")
  assert(pages == nil and why:find("GET x/junk: ", 1, true) == 1, tostring(why))
end

--- A request is cut off after the seconds its caller gives.
local function test_a_request_carries_its_time_limit()
  local client, timeouts = stepped(1, 0)
  assert(GithubApi.get(client, "a", 7))
  assert(GithubApi.request(client, "POST", "b", { ref = "r" }, 8))
  -- The fake's list is no object, so this one fails, once it has asked.
  assert(GithubApi.object(client, "GET", "d", nil, 6) == nil)
  assert(GithubApi.pages(client, "c", 9))
  assert(table.concat(timeouts, ",") == "7000000000,8000000000,6000000000,9000000000", table.concat(timeouts, ","))
end

local function test_pages_share_one_deadline_so_each_gets_the_time_left()
  local client, timeouts = stepped(3, 300)
  local pages, why = GithubApi.pages(client, "repos/o/r/x", 1)
  assert(pages ~= nil and #pages == 3, why)
  assert(timeouts[1] == 1000000000 and timeouts[2] == 999999700 and timeouts[3] == 999999400,
    table.concat(timeouts, ","))
end

local function test_pages_that_are_each_timely_fail_once_the_total_runs_out()
  local client, timeouts = stepped(5, 400000000)
  local pages, why = GithubApi.pages(client, "repos/o/r/x", 1)
  assert(pages == nil, "succeeded past the budget")
  assert(why:find("page 4", 1, true) and why:find("ran out", 1, true), why)
  assert(#timeouts == 3, "a request began after the deadline: " .. tostring(#timeouts))
  assert(assert(timeouts[1]) > assert(timeouts[2]) and assert(timeouts[2]) > assert(timeouts[3]))
end
