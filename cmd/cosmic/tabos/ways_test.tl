--- Holds [`cmd.cosmic.tabos.ways`]: what is private, and where each key goes.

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
local function sent(origin: string, path: string, name: string, value: string, keyed?: boolean, inside?: boolean): string
  local got, why = Ways.send({ origin = origin, path = path, headers = { { "accept", "a" }, { name, value } }, keyed = keyed == true, inside = inside == true },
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
  assert(sent("https://api.anthropic.com", "/v1/messages", "x-api-key", claude) ==
      "true x-api-key=KEY-anthropic anthropic-dangerous-direct-browser-access=true")
  assert(sent("https://api.anthropic.com", "/v1/messages", "x-api-key", claude, false, true):find("cannot use the Anthropic key", 1, true) ~= nil)
  assert(sent("https://api.openai.com", "/v1/responses", "authorization", "Bearer " .. openai) == "true authorization=Bearer KEY-openai")
  assert(sent("https://openrouter.ai", "/api/v1/models/x/endpoints", "authorization", "Bearer " .. router) == "true authorization=Bearer KEY-openrouter")
  local google, gemini = "https://generativelanguage.googleapis.com", "AIza-kept-by-this-tab"
  assert(sent(google, "/v1beta/models/gemini-helium:streamGenerateContent", "x-goog-api-key", gemini) == "true x-goog-api-key=KEY-gemini")
  assert(sent(google, "/v1beta/models", "x-goog-api-key", "AIza-other", true):find("cosmic agent key gemini", 1, true) ~= nil)
  assert(sent("https://api.openai.com", "/v1/responses", "authorization", "Bearer sk-other") == "false authorization=Bearer sk-other")
  assert(sent("https://api.openai.com", "/v1/responses", "authorization", "Bearer sk-other", true):find("cosmic agent key openai", 1, true) ~= nil)
  assert(sent("https://api.openai.com", "/v1/responses", "authorization", "Bearer " .. openai, true) == "true authorization=Bearer KEY-openai")
  assert(sent("https://example.com", "/", "authorization", "Bearer mine") == "false authorization=Bearer mine")
  local wrong = {
    { "https://evil.example", "/v1/responses", "authorization", "Bearer " .. openai },
    { "https://api.openai.com:444", "/v1/responses", "authorization", "Bearer " .. openai },
    { "http://api.openai.com", "/v1/responses", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/files", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/responses/x", "authorization", "Bearer " .. openai },
    { "https://api.openai.com", "/v1/models", "x-api-key", claude },
    { "https://api.anthropic.com", "/v1/files", "x-api-key", claude },
    { google, "/v1beta/files", "x-goog-api-key", gemini },
    { "https://openrouter.ai", "/api/v1/keys", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/modelsx", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/models/..%2Fkeys", "authorization", "Bearer " .. router },
    { "https://openrouter.ai", "/api/v1/models/..%5ckeys", "authorization", "Bearer " .. router },
  }
  for _, one in ipairs(wrong) do
    local said = sent(one[1]!, one[2]!, one[3]!, one[4]!)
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

local function test_what_goes_to_the_api_of_github_follows_it()
  for origin, follows in pairs({ ["https://api.github.com"] = true, ["https://api.github.com:8443"] = false, ["https://example.com"] = false }) do
    local got = assert(Ways.send({ origin = origin, path = "/repos/o/r", headers = {}, keyed = false, inside = false }, function(_: string): string
      return ""
    end))
    assert(got.follows == follows, origin)
  end
end

local function test_the_token_goes_to_the_api_of_github_alone()
  local api, bearer = "https://api.github.com", "Bearer " .. Ways.GITHUB
  for _, path in ipairs({ "/user", "/graphql", "/repos/o/r/git/refs/heads/a%2Fb" }) do
    assert(sent(api, path, "authorization", bearer) == "false authorization=Bearer KEY-github", path)
    assert(sent(api, path, "authorization", "token " .. Ways.GITHUB, false, true) == "false authorization=token KEY-github", path)
  end
  for _, origin in ipairs({ "https://raw.githubusercontent.com", "https://api.github.com:8443", "https://api.github.com.example" }) do
    assert(sent(origin, "/repos/o/r", "authorization", bearer):find("api.github.com alone", 1, true) ~= nil, origin)
  end
  assert(sent(api, "/repos/o/r", "x-github-api-version", "2022-11-28") == "false")
end
