--- cosmic.github against a fake transport: each test hands a `request`
--- that records what was sent and answers as GitHub does. No network.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local GithubFixture = require("internal.build.github_fixture")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Stream = require("cosmic.stream")
local HttpReplyFixture = require("internal.build.http_reply_fixture")

local type Sent = GithubFixture.Sent
local fake = GithubFixture.fake

local REPO <const> = "https://github.com/whilp/scratch"

--- An SSH remote of github.com reads as its HTTPS URL; an Enterprise
--- host is read only where the caller names it, with its own API root.
local function test_repository_reads_ssh_and_enterprise_remotes()
  for _, url in ipairs({ "git@github.com:whilp/scratch.git", "ssh://git@github.com/whilp/scratch", "git@GitHub.com:whilp/scratch" }) do
    local repo, why = Github.repository(url)
    assert(repo ~= nil, tostring(why))
    assert(repo.owner == "whilp" and repo.name == "scratch" and repo.url == REPO .. ".git" and repo.host == "github.com" and
        repo.api == "https://api.github.com", url)
  end
  local _, why = Github.repository("https://git.example.com/a/b")
  assert(tostring(why):find("not a github.com repository URL", 1, true) ~= nil, tostring(why))
  for _, url in ipairs({ "https://git.example.com/a/b.git", "git@Git.Example.com:a/b.git" }) do
    local repo, ewhy = Github.repository(url, { "git.example.com" })
    assert(repo ~= nil, tostring(ewhy))
    assert(repo.url == "https://git.example.com/a/b.git" and repo.api == "https://git.example.com/api/v3", url)
  end
  local _, token = Github.repository("https://gitlab.com/a/b?access_token=SECRET")
  assert(tostring(token):find("SECRET", 1, true) == nil, tostring(token))
  local _, other = Github.repository("https://gitlab.com/a/b", { "git.example.com" })
  assert(tostring(other):find("not a GitHub repository URL", 1, true) ~= nil, tostring(other))
end

--- An App key, made once: RSA, as GitHub makes them.
local KEY <const> = Key.generate("rsa")

--- A repository URL is github.com's, with or without `.git`; another
--- host, a path that is not owner/name, or credentials are refused.
local function test_repository_reads_github_urls()
  for _, url in ipairs({ REPO, REPO .. ".git", REPO .. "/", REPO .. ".git/" }) do
    local repo = assert(Github.repository(url))
    assert(repo.owner == "whilp" and repo.name == "scratch" and repo.url == REPO .. ".git", url)
  end
  for _, url in ipairs({ "https://gitlab.com/a/b", "https://github.com/a", "https://github.com/a/b/c",
      "http://github.com/a/b", "https://github.com/a/..", "https://github.com/a.b/c" }) do
    local repo, why = Github.repository(url)
    assert(repo == nil and tostring(why):find("not a github.com repository URL", 1, true) ~= nil, url)
  end
  for _, url in ipairs({ "https://x-access-token:SECRET@github.com/a/b", "https://x:SE/CRET@github.com/a/b",
      "ssh://me:SECRET@github.com/a/b", "git@x:SE@github.com:a/b" }) do
    local _, why = Github.repository(url)
    assert(tostring(why):find("credentials", 1, true) ~= nil and tostring(why):find("SE", 1, true) == nil,
      tostring(why))
  end
end

--- Git authenticates to github.com with the token as a Basic password.
local function test_push_headers_carry_the_token()
  local headers = Github.push_headers("t0k")
  assert(headers["Authorization"] == "Basic " .. Codec.base64("x-access-token:t0k"), headers["Authorization"])
end

--- The App's JWT is RS256, signed by its key, names the App, and is
--- backdated a minute and good for nine more. A key GitHub cannot take
--- is refused.
local function test_app_jwt_is_signed_by_the_key()
  local token = assert(Github.app_jwt({ id = "Iv23abc", key = KEY }, 1000000))
  local jws = assert(Jose.verify(token, { assert(Jose.key(Jose.jwk(KEY.public))) }))
  assert(jws.alg == "RS256", jws.alg)
  local _, why = Github.app_jwt({ id = "Iv23abc", key = Key.generate("p256") })
  assert(tostring(why):find("a GitHub App's key is RSA, and this one is p256", 1, true) ~= nil, tostring(why))
  local claims = assert(Json.decode_object(jws.payload))
  assert(claims["iss"] == "Iv23abc" and claims["iat"] == 1000000 - 60 and claims["exp"] == 1000000 + 540,
    jws.payload)
end

--- The installation token is asked for the one repository and the
--- permissions a push and a pull request need, under the App's JWT.
local function test_installation_token_is_narrowed_to_the_repository()
  local sent: mut {Sent} = {}
  local opts = fake({
    { status = 200, body = '{"id": 42, "account": {"login": "whilp"}}' },
    { status = 201, body = '{"token": "ghs_x", "expires_at": "2026-11-28T20:00:00Z", "permissions": {}}' },
  }, sent)
  local app: Github.App = { id = "Iv23abc", key = KEY }
  local token = assert(Github.installation_token(app, assert(Github.repository(REPO)), nil, opts))
  assert(token.token == "ghs_x" and token.expires_at == "2026-11-28T20:00:00Z")
  assert(#sent == 2)
  assert(sent[1]!.method == "GET" and sent[1]!.url == "https://api.github.com/repos/whilp/scratch/installation",
    sent[1]!.url)
  assert(sent[2]!.method == "POST" and sent[2]!.url == "https://api.github.com/app/installations/42/access_tokens",
    sent[2]!.url)
  for _, s in ipairs(sent) do
    local bearer = s.headers["Authorization"]!:match("^Bearer (.+)$")
    assert(bearer ~= nil and Jose.decode(bearer) ~= nil, s.headers["Authorization"])
    assert(s.headers["X-GitHub-Api-Version"] == "2022-11-28" and s.headers["Accept"] == "application/vnd.github+json")
  end
  local body = sent[2]!.body
  local repos = Json.array_of(body["repositories"])
  assert(repos ~= nil and #repos == 1 and repos[1] == "scratch", (Json.encode(body)))
  local permissions = Json.object_of(body["permissions"]) or {}
  assert(permissions["contents"] == "write" and permissions["pull_requests"] == "write", (Json.encode(body)))
  -- The caller's permissions, and an API root of its own.
  local more: mut {Sent} = {}
  local faked = fake({ { status = 200, body = '{"id": 1}' }, { status = 201, body = '{"token": "t", "expires_at": "e"}' } },
    more)
  local other: Github.Options = { timeout_ns = faked.timeout_ns, request = faked.request, api = "https://ghe.test/api/v3/" }
  assert(Github.installation_token(app, assert(Github.repository(REPO)), { contents = "read" }, other))
  assert(more[2]!.url == "https://ghe.test/api/v3/app/installations/1/access_tokens", more[2]!.url)
  local asked = Json.object_of(more[2]!.body["permissions"]) or {}
  assert(asked["contents"] == "read" and asked["pull_requests"] == nil, (Json.encode(more[2]!.body)))
end

--- A pull request is opened with the token and the fields given, and
--- its number and page come back.
local function test_create_pull_opens_one()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 201, body = '{"number": 7, "html_url": "https://github.com/whilp/scratch/pull/7"}' } }, sent)
  local pull = assert(Github.create_pull("ghs_x", assert(Github.repository(REPO)), {
    title = "Add x", head = "agent/x", base = "main", body = "Why.", draft = true,
  }, opts))
  assert(pull.number == 7 and pull.url == "https://github.com/whilp/scratch/pull/7")
  assert(sent[1]!.method == "POST" and sent[1]!.url == "https://api.github.com/repos/whilp/scratch/pulls")
  assert(sent[1]!.headers["Authorization"] == "Bearer ghs_x")
  assert(sent[1]!.headers["Content-Type"] == "application/json")
  local body = sent[1]!.body
  assert(body["title"] == "Add x" and body["head"] == "agent/x" and body["base"] == "main" and
      body["body"] == "Why." and body["draft"] == true, (Json.encode(body)))
end

--- What GitHub says of a refusal is in the error, and the token is not.
local function test_refusals_name_what_github_said()
  local repo = assert(Github.repository(REPO))
  local pull: Github.NewPull = { title = "Add x", head = "agent/x", base = "main" }
  local _, why = Github.create_pull("ghs_SECRET", repo, pull, fake({ { status = 422,
    body = '{"message": "Validation Failed", "errors": [{"message": "A pull request already exists for whilp:agent/x."}]}' },
  }, {}))
  assert(tostring(why):find("POST /repos/whilp/scratch/pulls: status 422, Validation Failed: " ..
      "A pull request already exists for whilp:agent/x.", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("SECRET", 1, true) == nil, tostring(why))
  _, why = Github.create_pull("t", repo, pull, fake({ { status = 502, body = "<html>bad gateway</html>" } }, {}))
  assert(tostring(why):find("status 502", 1, true) ~= nil, tostring(why))
  _, why = Github.create_pull("t", repo, pull, fake({ { status = 422, body =
      '{"message": "Validation Failed", "errors": [{"resource": "PullRequest", "field": "head", "code": "invalid"}]}' } }, {}))
  assert(tostring(why):find("Validation Failed: resource PullRequest, field head, code invalid", 1, true) ~= nil,
    tostring(why))
  _, why = Github.create_pull("t", repo, pull, fake({}, {}))
  assert(tostring(why):find("no reply for", 1, true) ~= nil, tostring(why))
  -- A transport whose error holds the credentials has them cut out.
  local leaky: Github.Options = { timeout_ns = Clock.seconds(1), request = function(_: string, _: string,
                                                                                    how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return nil, Failure.new("refused " .. tostring((how.headers or {})["Authorization"]))
  end }
  _, why = Github.create_pull("ghs_SECRET", repo, pull, leaky)
  assert(tostring(why):find("refused Bearer <token>", 1, true) ~= nil, tostring(why))
  local app: Github.App = { id = "1", key = KEY }
  local _, twhy = Github.installation_token(app, repo, nil, fake({ { status = 404, body = '{"message": "Not Found"}' } }, {}))
  assert(tostring(twhy):find("GET /repos/whilp/scratch/installation: status 404, Not Found", 1, true) ~= nil,
    tostring(twhy))
end

--- A comment is posted to the issue's conversation, and the
--- conversation's comments are read back oldest first.
local function test_comments_post_and_list()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local one = '{"id": 5, "user": {"login": "octocat"}, "body": "Looks good.", "created_at": "2026-11-29T20:00:00Z", ' ..
    '"html_url": "https://github.com/whilp/scratch/pull/7#issuecomment-5"}'
  local made = assert(Github.comment("ghs_x", repo, 7, "Looks good.", fake({ { status = 201, body = one } }, sent)))
  assert(made.id == 5 and made.author == "octocat" and made.body == "Looks good.", made.url)
  assert(sent[1]!.method == "POST" and sent[1]!.url == "https://api.github.com/repos/whilp/scratch/issues/7/comments")
  assert(sent[1]!.body["body"] == "Looks good.")
  sent = {}
  local listed = assert(Github.comments("ghs_x", repo, 7, fake({ { status = 200, body = "[" .. one .. "]" } }, sent)))
  assert(#listed == 1 and listed[1]!.id == 5)
  assert(sent[1]!.method == "GET" and
      sent[1]!.url == "https://api.github.com/repos/whilp/scratch/issues/7/comments?per_page=100", sent[1]!.url)
  local _, why = Github.comments("t", repo, 7, fake({ { status = 200, body = '{"message": "x"}' } }, {}))
  assert(tostring(why):find("not a list", 1, true) ~= nil, tostring(why))
end

--- A pull request's state carries its head and its checks; a token that
--- may not list checks leaves them out and says why.
local function test_pull_state_reads_the_pull_and_its_checks()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local pull = '{"number": 7, "title": "Add x", "state": "open", "draft": true, "merged": false, "mergeable": true, ' ..
    '"html_url": "https://github.com/whilp/scratch/pull/7", "head": {"ref": "agent/x", "sha": "abc"}, ' ..
    '"base": {"ref": "main", "sha": "def"}}'
  local state = assert(Github.pull_state("ghs_x", repo, 7, fake({ { status = 200, body = pull }, { status = 200,
    body = '{"total_count": 2, "check_runs": [{"name": "test", "status": "completed", "conclusion": "failure"}, ' ..
      '{"name": "lint", "status": "in_progress", "conclusion": null}]}' } }, sent)))
  assert(state.title == "Add x" and state.state == "open" and state.draft and not state.merged and state.mergeable == true)
  assert(state.head == "agent/x" and state.head_sha == "abc" and state.base == "main")
  local checks = state.checks!
  assert(#checks == 2 and checks[1]!.conclusion == "failure" and checks[2]!.conclusion == nil)
  assert(sent[2]!.url == "https://api.github.com/repos/whilp/scratch/commits/abc/check-runs?per_page=100", sent[2]!.url)
  local bare = assert(Github.pull_state("t", repo, 7, fake({ { status = 200, body = pull },
    { status = 403, body = '{"message": "Resource not accessible by integration"}' } }, {})))
  assert(bare.checks == nil and tostring(bare.checks_why):find("not accessible", 1, true) ~= nil, bare.checks_why)
  local odd = assert(Github.pull_state("t", repo, 7, fake({ { status = 200, body = pull },
    { status = 200, body = '{"total_count": 0}' } }, {})))
  assert(odd.checks == nil and tostring(odd.checks_why):find("lacks check_runs", 1, true) ~= nil, odd.checks_why)
end

--- One asset as GitHub lists it with its release; its `url` names
--- another host, which no request may follow.
local function asset_json(id: integer, name: string): string
  return string.format('{"id": %d, "name": "%s", "url": "https://elsewhere.test/a/%d", "browser_download_url": ' ..
      '"https://github.com/whilp/scratch/releases/download/v1/%s", "size": 12, "state": "uploaded", ' ..
      '"content_type": "application/octet-stream"}', id, name, id, name)
end

--- A release as GitHub sends it, with `assets` (JSON objects).
local function release_json(tag: string, draft: boolean, ...: string): string
  return string.format('{"id": 9, "tag_name": "%s", "name": null, "draft": %s, "prerelease": true, ' ..
      '"target_commitish": "main", "published_at": %s, "html_url": "https://github.com/whilp/scratch/releases/tag/%s", ' ..
      '"upload_url": "https://uploads.github.com/repos/whilp/scratch/releases/9/assets{?name,label}", "assets": [%s]}',
    tag, tostring(draft), if draft then "null" else '"2026-12-20T10:00:00Z"' end, tag, table.concat({ ... }, ","))
end

--- The latest release is read whole, its assets with it; a read with
--- no token sends no Authorization, and a repository with none fails
--- with GitHub's 404 as its code.
local function test_latest_release_reads_the_release_and_its_assets()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local release = assert(Github.latest_release("", repo, fake({ { status = 200,
    body = release_json("v1", false, asset_json(1, "tool"), asset_json(2, "SHA256SUMS")) } }, sent)))
  assert(release.id == 9 and release.tag == "v1" and release.name == "" and not release.draft and release.prerelease)
  assert(release.target == "main" and release.published_at == "2026-12-20T10:00:00Z", release.published_at)
  assert(#release.assets == 2 and release.assets[2]!.name == "SHA256SUMS" and release.assets[1]!.size == 12)
  assert(release.assets[1]!.download_url == "https://github.com/whilp/scratch/releases/download/v1/tool")
  assert(sent[1]!.url == "https://api.github.com/repos/whilp/scratch/releases/latest", sent[1]!.url)
  assert(sent[1]!.headers["Authorization"] == nil, sent[1]!.headers["Authorization"])
  local _, none = Github.latest_release("t", repo, fake({ { status = 404, body = '{"message": "Not Found"}' } }, {}))
  assert(none ~= nil and none.code == 404 and tostring(none):find("no latest release", 1, true) ~= nil, tostring(none))
  local _, odd = Github.latest_release("t", repo, fake({ { status = 200, body = '{"id": 9}' } }, {}))
  assert(tostring(odd):find("lacks id, tag_name", 1, true) ~= nil, tostring(odd))
end

--- A release is found by its tag, escaped in the path; a tag with no
--- release is false, a refusal fails with its status, and a tag that
--- would leave the path is refused unasked.
local function test_release_by_tag_finds_one_or_none()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local found, why_found = Github.release_by_tag("ghs_x", repo, "rel/v1 x", fake({ { status = 200,
    body = release_json("rel/v1 x", false) } }, sent))
  assert(found ~= nil and found ~= false, tostring(why_found))
  assert(found.tag == "rel/v1 x" and #found.assets == 0)
  assert(sent[1]!.url == "https://api.github.com/repos/whilp/scratch/releases/tags/rel%2Fv1%20x", sent[1]!.url)
  assert(sent[1]!.headers["Authorization"] == "Bearer ghs_x")
  local none = Github.release_by_tag("t", repo, "v2", fake({ { status = 404, body = '{"message": "Not Found"}' } }, {}))
  assert(none == false)
  local _, limited = Github.release_by_tag("t", repo, "v2", fake({ { status = 403, body = '{"message": "rate"}' } }, {}))
  assert(limited ~= nil and limited.code == 403, tostring(limited))
  for _, tag in ipairs({ "", ".", ".." }) do
    local asked: mut {Sent} = {}
    local _, why = Github.release_by_tag("t", repo, tag, fake({}, asked))
    assert(tostring(why):find("not a tag", 1, true) ~= nil and #asked == 0, tostring(why))
  end
end

--- A generic read goes under the repository's path and fails with the
--- status as its code.
local function test_get_reads_under_the_repository()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local got, why_got = Github.get("", repo, "git/matching-refs/tags", fake({ { status = 200, body = '[{"ref": "x"}]' } },
    sent))
  assert(got ~= nil, tostring(why_got))
  assert(#(Json.array_of(got) or {}) == 1)
  assert(sent[1]!.url == "https://api.github.com/repos/whilp/scratch/git/matching-refs/tags", sent[1]!.url)
  local _, why = Github.get("", repo, "commits", fake({ { status = 429, body = "{}" } }, {}))
  assert(why ~= nil and why.code == 429, tostring(why))
  for _, path in ipairs({ "../../x", "a/./b", "%2e%2E/x", "/user", "..?x=1" }) do
    local asked: mut {Sent} = {}
    local _, out = Github.get("t", repo, path, fake({}, asked))
    assert(tostring(out):find("a path under the repository", 1, true) ~= nil and #asked == 0, path)
  end
end

--- An asset is downloaded from the API's URL made from its id, never
--- the URL the reply named, with the token, following GitHub's one
--- redirect to https only, checked against the digest given; a mismatch
--- keeps its kind, and a refusal its status.
local function test_download_asset_asks_the_api_by_id()
  local repo = assert(Github.repository(REPO))
  local release = assert(Github.latest_release("", repo, fake({ { status = 200,
    body = release_json("v1", false, asset_json(77, "tool")) } }, {})))
  local asked: mut {string} = {}
  local given: mut {Http.DownloadOptions} = {}
  local opts: Github.Options = { timeout_ns = Clock.seconds(5), download = function(url: string, _: string,
                                                                                    how: Http.DownloadOptions): (true) | (nil, Failure)
    asked[#asked + 1] = url
    given[#given + 1] = how
    if #asked == 2 then
      return nil, Failure.mismatch("sha256 mismatch: want aa, got bb", "o/tool")
    end
    if #asked == 3 then return nil, Failure.coded("x: HTTP 404", 404) end
    if #asked == 4 then return nil, Failure.new("connect failed sending Bearer ghs_SECRET") end
    return true
  end }
  local asset = release.assets[1]!
  assert(Github.download_asset("ghs_x", repo, asset, "o/tool", opts, "aa"))
  assert(asked[1] == "https://api.github.com/repos/whilp/scratch/releases/assets/77", asked[1])
  local how = given[1]!
  local headers = how.headers or {}
  assert(headers["Authorization"] == "Bearer ghs_x" and headers["Accept"] == "application/octet-stream")
  assert(how.follow == true and how.max_redirects == 1 and how.classical == true)
  local protocols = how.redirect_protocols or {}
  assert(#protocols == 1 and protocols[1] == "https")
  assert((how.digests or {})["sha256"] == "aa" and how.max_bytes == asset.size)
  local _, mismatch = Github.download_asset("ghs_x", repo, asset, "o/tool", opts, "aa")
  assert(mismatch ~= nil and mismatch.kind == "mismatch" and mismatch.message:find("tool", 1, true) ~= nil,
    tostring(mismatch))
  local _, missing = Github.download_asset("ghs_x", repo, asset, "o/tool", opts)
  assert(missing ~= nil and missing.code == 404 and (given[3]!.digests == nil), tostring(missing))
  local _, leaked = Github.download_asset("ghs_SECRET", repo, asset, "o/tool", opts)
  assert(tostring(leaked):find("SECRET", 1, true) == nil, tostring(leaked))
  local _, open = Github.download_asset("t", repo, { ...asset, state = "open" }, "o/tool", opts)
  assert(tostring(open):find("has not finished", 1, true) ~= nil and #asked == 4, tostring(open))
end

--- What was sent to each hop of a GET of an asset over `script`, and
--- the options: the request stand-in opens over the scripted transport
--- with the headers, redirects and timeout [`Github.asset_bytes`]
--- chose, the schemes a redirect may take as `protocols` names where
--- given (a script cannot speak TLS).
local function over_script(script: {string}, protocols?: {string}): Github.Options, {string}
  local sent: mut {string} = {}
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local response, trouble = Http.open(url, { method = method, headers = how.headers, follow = how.follow,
      max_redirects = how.max_redirects, redirect_protocols = protocols or how.redirect_protocols,
      timeout_ns = how.timeout_ns, script = script })
    if response == nil then return nil, trouble end
    local body = Stream.read_all(response) or ""
    local text = response:sent()
    sent[#sent + 1] = text
    local _, _ = response:close()
    return { status = response.status, body = body, headers = response.headers }
  end
  return { timeout_ns = Clock.seconds(30), api = "http://api.test", request = request }, sent
end

local reply = HttpReplyFixture.whole

--- The redirect from the API to the blob store carries no token: it
--- goes to the API's origin alone. A redirect to http, or a second
--- redirect, fails.
local function test_asset_bytes_leaves_the_token_at_the_api()
  local repo = assert(Github.repository(REPO))
  local asset: Github.Asset = { id = 5, name = "SHA256SUMS", api_url = "", download_url = "", size = 3, state = "uploaded",
    content_type = "" }
  local opts, sent = over_script({ reply("302 Found", "Location: http://blob.test/signed?sig=1\r\n"),
    reply("200 OK", "", "sum") }, { "http", "https" })
  assert(Github.asset_bytes("ghs_SECRET", repo, asset, opts) == "sum")
  local hops = sent[1]!
  local blob_at = assert(hops:find("GET /signed?sig=1 HTTP/1.1", 1, true), hops)
  local api_part, blob_part = hops:sub(1, blob_at - 1), hops:sub(blob_at)
  assert(api_part:find("GET /repos/whilp/scratch/releases/assets/5 HTTP/1.1", 1, true) ~= nil, api_part)
  assert(api_part:find("Authorization: Bearer ghs_SECRET", 1, true) ~= nil, api_part)
  assert(blob_part:find("SECRET", 1, true) == nil, blob_part)
  local plain = over_script({ reply("302 Found", "Location: http://blob.test/x\r\n"), reply("200 OK", "", "sum") })
  local _, refused = Github.asset_bytes("t", repo, asset, plain)
  assert(refused ~= nil, "a redirect to http was followed")
  local twice = over_script({ reply("302 Found", "Location: http://blob.test/x\r\n"),
    reply("302 Found", "Location: http://blob.test/y\r\n"), reply("200 OK", "", "sum") }, { "http", "https" })
  local _, again = Github.asset_bytes("t", repo, asset, twice)
  assert(again ~= nil, "a second redirect was followed")
  local big: Github.Options = { timeout_ns = Clock.seconds(30), api = "http://api.test",
    request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      return Http.request(method, url, { ...how, script = { reply("200 OK", "", string.rep("x", 10)) } })
    end }
  local _, long = Github.asset_bytes("t", repo, asset, big, 4)
  assert(long ~= nil, "a body past max_bytes was read")
  assert(Github.asset_bytes("t", repo, asset, big, 10) == string.rep("x", 10))
  -- A transport whose error holds the token has it cut out.
  local leaky: Github.Options = { timeout_ns = Clock.seconds(1),
    request = function(_: string, _: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      return nil, Failure.new("refused " .. tostring((how.headers or {})["Authorization"]))
    end }
  local _, scrubbed = Github.asset_bytes("ghs_SECRET", repo, asset, leaky)
  assert(tostring(scrubbed):find("refused Bearer <token>", 1, true) ~= nil, tostring(scrubbed))
end

--- Every request takes a classical key exchange unless told not to, an
--- Enterprise host's too.
local function test_requests_take_a_classical_key_exchange_by_default()
  local seen: mut {boolean} = {}
  local function request(_: string, _: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    seen[#seen + 1] = how.classical == true
    return { status = 404, body = "{}", headers = {} }
  end
  local enterprise = assert(Github.repository("https://git.example.com/a/b", { "git.example.com" }))
  local _, _ = Github.release_by_tag("", enterprise, "v1", { timeout_ns = Clock.seconds(1), request = request })
  local _, _ = Github.release_by_tag("", enterprise, "v1", { timeout_ns = Clock.seconds(1), request = request,
    classical = false })
  assert(seen[1] == true and seen[2] == false, tostring(seen[2]))
end

--- A release is made with the fields given, a draft until published.
local function test_create_and_publish_a_release()
  local sent: mut {Sent} = {}
  local repo = assert(Github.repository(REPO))
  local draft = assert(Github.create_release("ghs_x", repo, { tag = "v1", target = "abc", body = "Notes.", draft = true },
    fake({ { status = 201, body = release_json("v1", true) } }, sent)))
  assert(draft.id == 9 and draft.draft and draft.published_at == nil)
  assert(sent[1]!.method == "POST" and sent[1]!.url == "https://api.github.com/repos/whilp/scratch/releases", sent[1]!.url)
  local body = sent[1]!.body
  assert(body["tag_name"] == "v1" and body["target_commitish"] == "abc" and body["body"] == "Notes." and
      body["draft"] == true and body["prerelease"] == false and body["name"] == nil, (Json.encode(body)))
  local patched: mut {Sent} = {}
  local published = assert(Github.publish_release("ghs_x", repo, draft,
    fake({ { status = 200, body = release_json("v1", false) } }, patched)))
  assert(not published.draft and published.published_at ~= nil)
  assert(patched[1]!.method == "PATCH" and patched[1]!.url == "https://api.github.com/repos/whilp/scratch/releases/9",
    patched[1]!.url)
  assert(patched[1]!.body["draft"] == false, (Json.encode(patched[1]!.body)))
  local _, taken = Github.create_release("t", repo, { tag = "v1" }, fake({ { status = 422,
    body = '{"message": "Validation Failed", "errors": [{"resource": "Release", "code": "already_exists", "field": "tag_name"}]}' } }, {}))
  assert(taken ~= nil and taken.code == 422 and tostring(taken):find("already_exists", 1, true) ~= nil, tostring(taken))
  local asked: mut {Sent} = {}
  local _, untagged = Github.create_release("t", repo, { tag = "" }, fake({}, asked))
  assert(untagged ~= nil and #asked == 0, tostring(untagged))
end

--- What an upload sent: its method, URL, headers and raw body.
local record Upload
  method: string
  url: string
  headers: {string:string}
  body: string
end

--- Options whose `request` answers with `status` and `body`, keeping each request in `uploads`.
local function uploading(status: integer, body: string, uploads: mut {Upload}, api?: string): Github.Options
  return { timeout_ns = Clock.seconds(5), api = api, request = function(method: string, url: string,
                                                                        how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local given = how.body
    uploads[#uploads + 1] = { method = method, url = url, headers = how.headers or {}, body = if given is string then given else "" end }
    assert(how.follow == false, "an upload follows no redirect")
    return { status = status, body = body, headers = {} }
  end }
end

--- An asset is uploaded to the upload host of the repository's API, at
--- the release's id, never at the `upload_url` the reply named; its name
--- is escaped, and a name the release holds fails with GitHub's 422.
local function test_upload_asset_goes_to_the_upload_host_by_id()
  local repo = assert(Github.repository(REPO))
  local release = assert(Github.latest_release("", repo, fake({ { status = 200,
    body = (release_json("v1", true):gsub("https://uploads%.github%.com", "https://evil.test")) } }, {})))
  local uploads: mut {Upload} = {}
  local asset = assert(Github.upload_asset("ghs_x", repo, release, "a b&c.tar", "bytes",
    uploading(201, asset_json(5, "a.b.c.tar"), uploads)))
  assert(asset.id == 5 and asset.name == "a.b.c.tar")
  local one = uploads[1]!
  assert(one.method == "POST" and one.url == "https://uploads.github.com/repos/whilp/scratch/releases/9/assets?name=a%20b%26c.tar",
    one.url)
  assert(one.headers["Authorization"] == "Bearer ghs_x" and one.headers["Content-Type"] == "application/octet-stream")
  assert(one.body == "bytes")
  local _, _ = Github.upload_asset("t", repo, release, "x.json", "{}", uploading(201, asset_json(6, "x.json"), uploads),
    "application/json")
  assert(uploads[2]!.headers["Content-Type"] == "application/json")
  local enterprise = assert(Github.repository("https://git.example.com/a/b", { "git.example.com" }))
  local _, _ = Github.upload_asset("t", enterprise, release, "x", "", uploading(201, asset_json(7, "x"), uploads))
  assert(uploads[3]!.url == "https://git.example.com/api/uploads/repos/a/b/releases/9/assets?name=x", uploads[3]!.url)
  local _, _ = Github.upload_asset("t", repo, release, "x", "", uploading(201, asset_json(8, "x"), uploads, "http://api.test/"))
  assert(uploads[4]!.url == "http://uploads.test/repos/whilp/scratch/releases/9/assets?name=x", uploads[4]!.url)
  -- An Enterprise host named api.* keeps its uploads on itself.
  local api_named = assert(Github.repository("https://API.corp.test/a/b", { "api.corp.test" }))
  local _, _ = Github.upload_asset("t", api_named, release, "x", "", uploading(201, asset_json(9, "x"), uploads))
  assert(uploads[5]!.url == "https://api.corp.test/api/uploads/repos/a/b/releases/9/assets?name=x", uploads[5]!.url)
  local _, _ = Github.upload_asset("t", repo, release, "x", "", uploading(201, asset_json(9, "x"), uploads,
    "https://api.github.test:8443/v1"))
  assert(uploads[6]!.url == "https://uploads.github.test:8443/v1/repos/whilp/scratch/releases/9/assets?name=x",
    uploads[6]!.url)
  for _, root in ipairs({ "https://u:p@api.github.com", "https://api.x@evil.test", "https://api.github.com/?q" }) do
    local before = #uploads
    local _, odd = Github.upload_asset("t", repo, release, "x", "", uploading(201, asset_json(9, "x"), uploads, root))
    assert(odd ~= nil and #uploads == before, root)
  end
  local _, held = Github.upload_asset("t", repo, release, "x", "", uploading(422,
    '{"message": "Validation Failed", "errors": [{"resource": "ReleaseAsset", "code": "already_exists", "field": "name"}]}',
    uploads))
  assert(held ~= nil and held.code == 422 and tostring(held):find("holds an asset named x", 1, true) ~= nil, tostring(held))
  local count = #uploads
  local _, unnamed = Github.upload_asset("t", repo, release, "", "", uploading(201, "{}", uploads))
  assert(unnamed ~= nil and #uploads == count, tostring(unnamed))
  local leaky: Github.Options = { timeout_ns = Clock.seconds(1),
    request = function(_: string, _: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      return nil, Failure.new("refused " .. tostring((how.headers or {})["Authorization"]))
    end }
  local _, scrubbed = Github.upload_asset("ghs_SECRET", repo, release, "x", "", leaky)
  assert(tostring(scrubbed):find("refused Bearer <token>", 1, true) ~= nil, tostring(scrubbed))
end

--- An asset is deleted by its id; GitHub answers 204, and any other
--- status fails with it as the code.
local function test_delete_asset_by_id()
  local repo = assert(Github.repository(REPO))
  local asset: Github.Asset = { id = 5, name = "x", api_url = "https://evil.test/5", download_url = "", size = 0,
    state = "uploaded", content_type = "" }
  local uploads: mut {Upload} = {}
  assert(Github.delete_asset("ghs_x", repo, asset, uploading(204, "", uploads)))
  assert(uploads[1]!.method == "DELETE" and uploads[1]!.url == "https://api.github.com/repos/whilp/scratch/releases/assets/5",
    uploads[1]!.url)
  local _, gone = Github.delete_asset("t", repo, asset, uploading(404, '{"message": "Not Found"}', uploads))
  assert(gone ~= nil and gone.code == 404, tostring(gone))
end

--- Github.api reads an object from the API's root, caps the reply at 8 MiB unless the caller names a limit, takes
--- 204 as `{}` where it is wanted, and fails with the status as the code where it is not.
local function test_api_reads_an_object_with_a_capped_reply()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"login": "whilp"}' }, { status = 204, body = "" },
    { status = 204, body = "" }, { status = 200, body = "[1]" } }, sent)
  local user = assert(Github.api("GET", "/user", "ghu_x", opts))
  assert(Json.string_of(user["login"]) == "whilp")
  assert(sent[1]!.url == "https://api.github.com/user" and sent[1]!.headers["Authorization"] == "Bearer ghu_x")
  assert(sent[1]!.max_bytes == 8 * 1024 * 1024 and sent[1]!.classical == true, tostring(sent[1]!.max_bytes))
  local none = assert(Github.api("PUT", "/user/installations/9/repositories/7", "ghu_x", opts, 204))
  assert(next(none) == nil)
  local _, odd = Github.api("GET", "/user", "ghu_x", opts)
  assert(odd ~= nil and odd.code == 204, tostring(odd))
  local _, list = Github.api("GET", "/user", "", opts)
  assert(tostring(list):find("not a JSON object", 1, true) ~= nil, tostring(list))
  assert(sent[4]!.headers["Authorization"] == nil)
  local small: mut {Sent} = {}
  local limited = fake({ { status = 200, body = "{}" } }, small)
  assert(Github.api("GET", "/user", "t", { timeout_ns = limited.timeout_ns, request = limited.request, max_bytes = 4096 }))
  assert(small[1]!.max_bytes == 4096)
  for _, bad in ipairs({ "user", "/repos/o/..", "/repos/o/n/%2E%2e/x" }) do
    local _, why = Github.api("GET", bad, "t", opts)
    assert(tostring(why):find("a path under the API's root", 1, true) ~= nil, tostring(why))
  end
  assert(#sent == 4, "a refused path sends nothing")
  local _, blank = Github.api("GET", "/user", "t", fake({ { status = 200, body = "" } }, {}))
  assert(tostring(blank):find("the reply is not JSON", 1, true) ~= nil, tostring(blank))
  local host: mut {Sent} = {}
  local enterprise = assert(Github.repository("https://git.example.com/o/n", { "git.example.com" }))
  local far = fake({ { status = 200, body = '{"id": 1, "title": "t"}' } }, host)
  local _, _ = Github.pull_state("t", enterprise, 1, { timeout_ns = far.timeout_ns, request = far.request, max_bytes = 4096 })
  assert(host[1]!.url:find("^https://git.example.com/api/v3/") ~= nil and host[1]!.max_bytes == 4096, host[1]!.url)
end

--- A result can come with errors. Each way in which GitHub gives no result has a code of its own.
local function test_graphql_gives_the_result_and_the_errors()
  local sent: mut {Sent} = {}
  local replies: mut {GithubFixture.Reply} = {}
  local opts = fake(replies, sent)
  local function ask(status: integer, body: string, headers?: {string: string}): (Github.GraphqlReply) | (nil, Failure)
    replies[#replies + 1] = { status = status, body = body, headers = headers }
    return Github.graphql("t", "query { viewer { login } }", { number = 7 }, opts)
  end
  local got = assert(ask(200, '{"data": {"viewer": {"login": "whilp"}}, "errors": [{"type": "FORBIDDEN", "path": ["a", 1], "message": "no"}]}'))
  assert(Json.string_of(Json.object_of(got.data["viewer"])!["login"]) == "whilp")
  local first = got.errors[1]!
  assert(#got.errors == 1 and first.kind == "FORBIDDEN" and first.path == "a.1" and first.message == "no", first.path)
  assert(sent[1]!.method == "POST" and sent[1]!.url == "https://api.github.com/graphql", sent[1]!.url)
  local function fails(code: integer, status: integer, body: string, headers?: {string: string})
    local _, why = ask(status, body, headers)
    assert(why ~= nil and why.code == code, tostring(why))
  end
  fails(200, 200, '{"data": null, "errors": [{"type": "NOT_FOUND", "message": "gone"}]}')
  fails(200, 200, "[1]")
  fails(429, 200, '{"errors": [{"type": "RATE_LIMITED", "message": "wait"}]}')
  fails(429, 403, '{"message": "wait"}', { ["x-ratelimit-limit"] = "5000", ["x-ratelimit-remaining"] = "0" })
  fails(401, 403, '{"message": "no token"}', { ["x-ratelimit-limit"] = "0", ["x-ratelimit-remaining"] = "0" })
  fails(401, 401, '{"message": "Bad credentials"}')
end

local function test_a_diff_and_a_log_are_texts()
  local repo = assert(Github.repository(REPO))
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = "diff --git a/a b/a\n" }, { status = 200, body = "\u{feff}line\n" },
    { status = 406, body = '{"message": "too large"}' } }, sent)
  assert(Github.pull_diff("t", repo, 7, opts) == "diff --git a/a b/a\n")
  assert(Github.job_log("t", repo, 11, opts) == "line\n")
  local _, large = Github.pull_diff("t", repo, 8, opts)
  assert(large ~= nil and large.code == 406, tostring(large))
  assert(sent[1]!.url:find("/pulls/7$") ~= nil and sent[1]!.headers["Accept"] == "application/vnd.github.diff", sent[1]!.url)
  assert(sent[2]!.url:find("/actions/jobs/11/logs$") ~= nil, sent[2]!.url)
end
