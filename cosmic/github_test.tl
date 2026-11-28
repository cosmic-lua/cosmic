--- cosmic.github against a fake transport: each test hands a `request`
--- that records what was sent and answers as GitHub does. No network.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")

local record Sent
  method: string
  url: string
  headers: {string:string}
  body: {string: Json.Value}
end

--- A transport that answers each request with the next of `replies`
--- (status and JSON body) and appends what it was sent to `sent`.
local record Reply
  status: integer
  body: string
end

local function fake(replies: {Reply}, sent: mut {Sent}): Github.Options
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Body) | (nil, Failure)
    local reply = replies[#sent + 1]
    local body: {string: Json.Value} = {}
    if how.body ~= nil then body = assert(Json.decode_object(how.body!)) end
    sent[#sent + 1] = { method = method, url = url, headers = how.headers or {}, body = body }
    if reply == nil then return nil, Failure.new("no reply for " .. url) end
    return { status = reply.status, body = reply.body, headers = {} }
  end
  return { timeout_ns = Clock.seconds(30), request = request }
end

local REPO <const> = "https://github.com/whilp/scratch"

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
  for _, url in ipairs({ "https://x-access-token:SECRET@github.com/a/b", "https://x:SE/CRET@github.com/a/b" }) do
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
                                                                                    how: Http.RequestOptions): (Http.Body) | (nil, Failure)
    return nil, Failure.new("refused " .. tostring((how.headers or {})["Authorization"]))
  end }
  _, why = Github.create_pull("ghs_SECRET", repo, pull, leaky)
  assert(tostring(why):find("refused Bearer <token>", 1, true) ~= nil, tostring(why))
  local app: Github.App = { id = "1", key = KEY }
  local _, twhy = Github.installation_token(app, repo, nil, fake({ { status = 404, body = '{"message": "Not Found"}' } }, {}))
  assert(tostring(twhy):find("GET /repos/whilp/scratch/installation: status 404, Not Found", 1, true) ~= nil,
    tostring(twhy))
end
