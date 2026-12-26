--- Holds [`cmd.cosmic.tabos.ways`]: what is private, and where each key goes.

local Json = require("cosmic.json")
local Ways = require("cmd.cosmic.tabos.ways")

local function test_what_is_never_asked_of_the_public()
  local ours = { "glance", "glance.my-net.example.com", "a.ts.net", "A.ts.net.", "2130706433", "0x7f000001", "127.1", "192.168.001.001", "", "nas.local", "x.internal", "a.localhost", "0.0.0.0", "10.1.2.3", "127.0.0.1",
    "100.64.0.1", "100.127.255.1", "169.254.1.1", "172.16.0.1", "172.31.0.1", "192.168.1.1", "::", "::1", "fd7a:115c:a1e0::1", "fc00::1", "fe80::1", "::ffff:a00:1", "::ffff:6440:1", "100.64.0.1." }
  for _, host in ipairs(ours) do
    assert(Ways.own(host, "my-net.example.com"), host)
  end
  local others = { "example.com", "my-net.example.com", "my-net.example.com.", "notmy-net.example.com", "ts.net", "ats.net", "100.63.0.1", "100.128.0.1", "172.15.0.1",
    "172.32.0.1", "192.169.1.1", "11.0.0.1", "169.253.1.1", "2606:4700::1", "::ffff", "8.8.8.8.", "::ffff:808:808" }
  for _, host in ipairs(others) do
    assert(not Ways.own(host, "my-net.example.com"), host)
  end
end

local function test_the_end_of_a_tailnets_names()
  assert(Ways.suffix("cosmic.Tail1234.ts.net.") == "tail1234.ts.net")
  assert(Ways.suffix("cosmic.com") == "", "one label is a whole part of the public's names")
  assert(Ways.suffix("cosmic") == "" and Ways.suffix("") == "")
end

--- What is sent for a request with one header, or why none is.
local function sent(origin: string, method: string, path: string, name: string, value: string, git?: boolean, keyed?: boolean, query?: string, inside?: boolean): string
  local got, why = Ways.send({ origin = origin, method = method, path = path, headers = { { "accept", "a" }, { name, value } }, git = git == true, keyed = keyed == true, inside = inside == true, query = query },
    function(id: string): string return "KEY-" .. id end)
  if got == nil then return why.message end
  local out: mut {string} = { tostring(got.secret) }
  for _, pair in ipairs(got.headers) do
    if pair[1] ~= "accept" then out[#out + 1] = (pair[1] or "") .. "=" .. (pair[2] or "") end
  end
  return table.concat(out, " ")
end

local function test_a_key_goes_to_its_company_alone()
  local claude, openai, router = "sk-ant-kept-by-this-tab", "sk-kept-by-this-tab", "sk-or-v1-kept-by-this-tab"
  assert(sent("https://api.anthropic.com", "POST", "/v1/messages", "x-api-key", claude) ==
      "true x-api-key=KEY-anthropic anthropic-dangerous-direct-browser-access=true")
  assert(sent("https://api.anthropic.com", "POST", "/v1/messages", "x-api-key", claude, false, false, nil, true):find("cannot use the Anthropic key", 1, true) ~= nil)
  assert(sent("https://api.openai.com", "POST", "/v1/responses", "authorization", "Bearer " .. openai) == "true authorization=Bearer KEY-openai")
  assert(sent("https://openrouter.ai", "GET", "/api/v1/models/x/endpoints", "authorization", "Bearer " .. router) == "true authorization=Bearer KEY-openrouter")
  assert(sent("https://api.openai.com", "POST", "/v1/responses", "authorization", "Bearer sk-other") == "false authorization=Bearer sk-other")
  assert(sent("https://api.openai.com", "POST", "/v1/responses", "authorization", "Bearer sk-other", false, true):find("cosmic agent key openai", 1, true) ~= nil)
  assert(sent("https://api.openai.com", "POST", "/v1/responses", "authorization", "Bearer " .. openai, false, true) == "true authorization=Bearer KEY-openai")
  assert(sent("https://example.com", "GET", "/", "authorization", "Bearer mine") == "false authorization=Bearer mine")
  local wrong = {
    { "https://evil.example", "/v1/responses", "authorization", "Bearer " .. openai },
    { "https://api.openai.com:444", "/v1/responses", "authorization", "Bearer " .. openai },
    { "http://api.openai.com", "/v1/responses", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/files", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/responses/x", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/models", "x-api-key", claude },
    { "https://api.anthropic.com", "/v1/files", "x-api-key", claude },
    { "https://openrouter.ai", "/api/v1/keys", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/modelsx", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/models/..%2Fkeys", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/models/..%5ckeys", "authorization", "Bearer " .. router },
  }
  for _, one in ipairs(wrong) do
    local said = sent(one[1]!, "GET", one[2]!, one[3]!, one[4]!)
    assert(said:find("goes to the models of .* alone") ~= nil, one[1]! .. one[2]! .. ": " .. said)
  end
end

local function test_a_name_that_was_typed_leads_to_its_addresses()
  local function of(typed: string, service?: boolean, public?: boolean): string
    return table.concat(Ways.sites(typed, service == true, public == true), " ")
  end
  assert(of("nas:8080/a") == "http://nas:8080/a https://nas:8080/a", of("nas:8080/a"))
  assert(of("glance", true) == "https://glance http://glance" and of("NAS.tail1.ts.net/a?b"):find("^https://NAS") ~= nil)
  -- A site of the public is never asked by http because https did not answer.
  assert(of("example.com/a:80", false, true) == "https://example.com/a:80" and of("example.com:443", false, true) == "https://example.com:443")
  assert(of("example.com:8080", false, true) == "http://example.com:8080" and of("[2001:db8::1]", false, true) == "https://[2001:db8::1]")
  assert(Ways.host("Nas.:80/x") == "nas" and Ways.host("[fd7a::1]:80") == "fd7a::1" and Ways.host("a?b:c") == "a")
  assert(Ways.host("me:pw@nas:80/x@y") == "nas" and Ways.host("[::ffff:a00:1]") == "10.0.0.1")
  assert(of("me:1@example.com/", false, true) == "https://me:1@example.com/", of("me:1@example.com/", false, true))
end

--- The GraphQL API could change all that the token may: it is asked for the texts of files alone.
local function test_the_token_goes_with_a_question_for_texts()
  local api, bearer = "https://api.github.com", "Bearer " .. Ways.GITHUB
  local function asks(query: string, git: boolean): boolean
    local body = assert(Json.encode({ query = query }))
    return sent(api, "POST", "/graphql", "authorization", bearer, git, false, body) == "true authorization=Bearer KEY-github"
  end
  local good = 'query{repository(owner:"o",name:"r.x"){b1:object(oid:"ab12"){...on Blob{text}} b2:object(oid:"cd34"){...on Blob{text}}}}'
  assert(asks(good, true) and not asks(good, false))
  for _, wrong in ipairs({ 'query{viewer{login}}', 'mutation{deleteRef(input:{refId:"x"}){clientMutationId}}', good .. " mutation{x}",
      'query{repository(owner:"o",name:"r"){issues{nodes{body}}}}', 'query{repository(owner:"o",name:"r"){b1:object(oid:"ab"){...on Blob{text}} id}}', "" }) do
    assert(not asks(wrong, true), wrong)
  end
end

local function test_the_token_goes_to_repositories_for_git()
  local api, bearer = "https://api.github.com", "Bearer " .. Ways.GITHUB
  local right = { { "GET", "/repos/o/r" }, { "GET", "/repos/o/r/git/trees/abc" }, { "GET", "/repos/o/r/commits" }, { "GET", "/repos/o/r/pulls/1" },
    { "POST", "/repos/o/r/git/blobs" }, { "POST", "/repos/o/r/git/refs" }, { "POST", "/repos/o/r/pulls" }, { "PATCH", "/repos/o/r/git/refs/heads/main" } }
  for _, one in ipairs(right) do
    assert(sent(api, one[1]!, one[2]!, "authorization", bearer, true) == "true authorization=Bearer KEY-github", one[2]!)
    assert(sent(api, one[1]!, one[2]!, "authorization", bearer, false):find("alone, for `git`", 1, true) ~= nil)
  end
  local wrong = { { "GET", "/user" }, { "GET", "/repos/o/r/hooks" }, { "GET", "/repos/o/r/gitx" }, { "DELETE", "/repos/o/r" }, { "PUT", "/repos/o/r/contents/x" },
    { "POST", "/repos/o/r/hooks" }, { "POST", "/repos/o/r/git/refs/x" }, { "POST", "/repos/o/r/pulls/1/merge" }, { "PATCH", "/repos/o/r/git/refs/tags/x" },
    { "PATCH", "/repos/o/r/git/refs/heads/" }, { "GET", "/repos/o/r/git/%2e%2e/hooks" }, { "GET", "/repos/o/r/git/..%2Fhooks" }, { "GET", "/repos/o" } }
  for _, one in ipairs(wrong) do
    local said = sent(api, one[1]!, one[2]!, "authorization", bearer, true)
    assert(said:find("alone, for `git`", 1, true) ~= nil, one[1]! .. one[2]! .. ": " .. said)
  end
  assert(sent("https://raw.githubusercontent.com", "GET", "/o/r/main/a", "authorization", bearer, true):find("alone", 1, true) ~= nil)
  assert(sent(api, "GET", "/repos/o/r", "x-github-api-version", "2022-11-28") == "false")
end
