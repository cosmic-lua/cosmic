--- cosmic.github_device against a fake transport that answers as GitHub does. No network.

local Failure = require("cosmic.failure")
local GithubDevice = require("cosmic.github_device")
local GithubFixture = require("internal.build.github_fixture")
local type Http = require("cosmic.http")

local type Sent = GithubFixture.Sent

--- Options whose requests are answered by `replies`, in order, and recorded in `sent`.
local function fake(replies: {GithubFixture.Reply}, sent: mut {Sent}, add?: boolean): GithubDevice.Options
  local f = GithubFixture.fake(replies, sent)
  return { timeout_ns = f.timeout_ns, request = f.request, add = add }
end

local CLIENT <const> = "Iv23liExample"

local function test_start_gives_the_codes()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"device_code":"dc1","user_code":"WDJB-MJHT",' ..
      '"verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}' } }, sent)
  local code = assert(GithubDevice.start(CLIENT, opts))
  assert(code.device_code == "dc1" and code.user_code == "WDJB-MJHT" and code.interval_seconds == 5 and code.expires_in_seconds == 900)
  assert(sent[1]!.method == "POST" and sent[1]!.url == "https://github.com/login/device/code", sent[1]!.url)
  assert(sent[1]!.body["client_id"] == CLIENT)
  assert(sent[1]!.headers["Accept"] == "application/json")
  assert(sent[1]!.max_bytes == 64 * 1024, tostring(sent[1]!.max_bytes))
end

local function test_poll_waits_slows_and_gets_a_token()
  local sent: mut {Sent} = {}
  local opts = fake({
    { status = 200, body = '{"error":"authorization_pending"}' },
    { status = 200, body = '{"error":"slow_down","interval":10}' },
    { status = 200, body = '{"access_token":"ghu_abc","expires_in":28800,"refresh_token":"ghr_def",' ..
        '"refresh_token_expires_in":15897600,"token_type":"bearer","scope":""}' },
  }, sent)
  local first = assert(GithubDevice.poll(CLIENT, "dc1", opts, 1000))
  assert(first.token == nil and first.interval_seconds == nil)
  local second = assert(GithubDevice.poll(CLIENT, "dc1", opts, 1000))
  assert(second.token == nil and second.interval_seconds == 10)
  local third = assert(GithubDevice.poll(CLIENT, "dc1", opts, 1000))
  local token = assert(third.token)
  assert(token.token == "ghu_abc" and token.refresh == "ghr_def")
  assert(token.expires_at == 1000 + 28800 and token.refresh_expires_at == 1000 + 15897600)
  assert(sent[3]!.url == "https://github.com/login/oauth/access_token")
  assert(sent[3]!.body["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code" and sent[3]!.body["device_code"] == "dc1")
  assert(sent[3]!.body["client_secret"] == nil)
end

local function test_poll_refuses_an_expired_or_denied_code()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"error":"expired_token"}' }, { status = 200, body = '{"error":"access_denied"}' } }, sent)
  local got, why = GithubDevice.poll(CLIENT, "dc1", opts)
  assert(got == nil and tostring(why):find("expired", 1, true) ~= nil, tostring(why))
  local got2, why2 = GithubDevice.poll(CLIENT, "dc1", opts)
  assert(got2 == nil and tostring(why2):find("cancelled", 1, true) ~= nil, tostring(why2))
end

local function test_refresh_takes_no_secret_and_names_no_token()
  local sent: mut {Sent} = {}
  local opts = fake({
    { status = 200, body = '{"access_token":"ghu_new","expires_in":28800,"refresh_token":"ghr_new","refresh_token_expires_in":15897600}' },
    { status = 200, body = '{"error":"bad_refresh_token","error_description":"ghr_old is bad"}' },
  }, sent)
  local token = assert(GithubDevice.refresh(CLIENT, "ghr_old", opts, 50))
  assert(token.token == "ghu_new" and token.refresh == "ghr_new" and token.expires_at == 50 + 28800)
  assert(sent[1]!.body["grant_type"] == "refresh_token" and sent[1]!.body["refresh_token"] == "ghr_old")
  assert(sent[1]!.body["client_secret"] == nil)
  local got, why = GithubDevice.refresh(CLIENT, "ghr_old", opts)
  assert(got == nil and tostring(why):find("bad_refresh_token", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("ghr_old", 1, true) == nil, tostring(why))
end

local function test_a_token_that_never_expires_is_never_stale()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"access_token":"ghu_forever","token_type":"bearer","scope":""}' } }, sent)
  local got = assert(GithubDevice.poll(CLIENT, "dc1", opts, 10))
  local token = assert(got.token)
  assert(token.expires_at == nil and token.refresh == nil)
  assert(not GithubDevice.stale(token, 1000000000))
  assert(GithubDevice.stale({ token = "t", expires_at = 1000 }, 800, 300))
  assert(not GithubDevice.stale({ token = "t", expires_at = 1000 }, 600, 300))
  assert(GithubDevice.stale({ token = "t", expires_at = math.mininteger }, 600, 300))
end

local function test_encode_and_decode_round_trip()
  local token: GithubDevice.Token = { token = "ghu_a", refresh = "ghr_b", expires_at = 5, refresh_expires_at = 9 }
  local back = assert(GithubDevice.decode(GithubDevice.encode(token)))
  assert(back.token == "ghu_a" and back.refresh == "ghr_b" and back.expires_at == 5 and back.refresh_expires_at == 9)
  assert(GithubDevice.decode("not json") == nil and GithubDevice.decode('{"token":""}') == nil)
end

local function test_login_names_the_user()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = '{"login":"whilp","id":189851}' }, { status = 401, body = '{"message":"Bad credentials"}' } }, sent)
  assert(assert(GithubDevice.login("ghu_abc", opts)) == "whilp")
  assert(sent[1]!.url == "https://api.github.com/user" and sent[1]!.headers["Authorization"] == "Bearer ghu_abc")
  assert(sent[1]!.max_bytes == 8 * 1024 * 1024 and sent[1]!.classical == true, tostring(sent[1]!.max_bytes))
  local got, why = GithubDevice.login("ghu_abc", opts)
  assert(got == nil and tostring(why):find("401", 1, true) ~= nil and tostring(why):find("ghu_abc", 1, true) == nil)
end

--- A request that fails naming the token more than once says why with no copy of it, and the login goes with the
--- API version every call names.
local function test_login_names_no_copy_of_the_token_when_its_request_fails()
  local headers: {string:string} = {}
  local opts: GithubDevice.Options = { timeout_ns = 1, request = function(_: string, _: string, how: Http.RequestOptions):
      (Http.Reply) | (nil, Failure)
    headers = how.headers or {}
    return nil, Failure.new("refused ghu_a.b%(c[, then ghu_a.b%(c[ again")
  end }
  local got, why = GithubDevice.login("ghu_a.b%(c[", opts)
  assert(got == nil and tostring(why):find("ghu_a", 1, true) == nil, tostring(why))
  assert(tostring(why):find("<token>, then <token> again", 1, true) ~= nil, tostring(why))
  assert(headers["X-GitHub-Api-Version"] == "2022-11-28")
end

--- Every request, to github.com and to its API, takes a classical key exchange unless told not to.
local function test_requests_take_a_classical_key_exchange_by_default()
  for _, given in ipairs({ "nil", "true", "false" }) do
    local seen: mut {string} = {}
    local opts: GithubDevice.Options = { timeout_ns = 1, classical = if given == "nil" then nil else given == "true" end,
      request = function(_: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        local line = url .. " " .. tostring(how.classical)
        seen[#seen + 1] = line
        return { status = 404, body = "{}", headers = {} }
      end }
    local _, _ = GithubDevice.start(CLIENT, opts)
    local _, _ = GithubDevice.poll(CLIENT, "dc1", opts)
    local _, _ = GithubDevice.refresh(CLIENT, "ghr_old", opts)
    local _, _ = GithubDevice.login("ghu_abc", opts)
    local want = " " .. tostring(given ~= "false")
    local expected = table.concat({ "https://github.com/login/device/code" .. want,
      "https://github.com/login/oauth/access_token" .. want, "https://github.com/login/oauth/access_token" .. want,
      "https://api.github.com/user" .. want }, "\n")
    assert(table.concat(seen, "\n") == expected, table.concat(seen, "\n"))
  end
end

local INSTALL <const> = "https://github.com/apps/a-cosmic-agent/installations/new"
local REPO_REPLY <const> = '{"id":7,"owner":{"id":42,"login":"whilp","type":"User"}}'

local function test_reach_finds_an_install_on_all_repositories()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = REPO_REPLY },
    { status = 200, body = '{"installations":[{"id":9,"account":{"id":42},"repository_selection":"all"}]}' } }, sent)
  local got = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, opts))
  assert(got.state == "yes" and got.installation == 9 and got.fix == nil)
  assert(sent[1]!.url == "https://api.github.com/repos/whilp/agent")
  assert(sent[2]!.url == "https://api.github.com/user/installations?per_page=100&page=1", sent[2]!.url)
end

local function test_reach_links_the_install_page_where_the_owner_has_none()
  local opts = fake({ { status = 200, body = REPO_REPLY },
    { status = 200, body = '{"installations":[{"id":9,"account":{"id":5},"repository_selection":"all"}]}' } }, {})
  local got = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, opts))
  assert(got.state == "none" and got.fix == INSTALL .. "/permissions?target_id=42", tostring(got.fix))
end

--- Without `add`, reach only reads: a repository missing from the installation is linked to its settings, and no
--- PUT changes the person's installation.
local function test_reach_without_add_sends_no_put()
  local sent: mut {Sent} = {}
  local selected = '{"installations":[{"id":9,"account":{"id":42},"repository_selection":"selected"}]}'
  local opts = fake({ { status = 200, body = REPO_REPLY }, { status = 200, body = selected },
    { status = 200, body = '{"repositories":[{"id":8}]}' }, { status = 204, body = "" } }, sent)
  local got = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, opts))
  assert(got.state == "account" and got.fix == "https://github.com/settings/installations/9", tostring(got.fix))
  assert(#sent == 3, tostring(#sent))
  for _, one in ipairs(sent) do
    assert(one.method ~= "PUT", one.url)
  end
end

local function test_reach_adds_a_missing_repository_or_links_the_installation()
  local sent: mut {Sent} = {}
  local selected = '{"installations":[{"id":9,"account":{"id":42},"repository_selection":"selected"}]}'
  local opts = fake({ { status = 200, body = REPO_REPLY }, { status = 200, body = selected },
    { status = 200, body = '{"repositories":[{"id":8}]}' }, { status = 204, body = "" } }, sent, true)
  local got = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, opts))
  assert(got.state == "added" and got.installation == 9)
  assert(sent[4]!.method == "PUT" and sent[4]!.url == "https://api.github.com/user/installations/9/repositories/7")
  local refused = fake({ { status = 200, body = REPO_REPLY }, { status = 200, body = selected },
    { status = 200, body = '{"repositories":[]}' }, { status = 403, body = '{"message":"Resource not accessible"}' } }, {}, true)
  local linked = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, refused))
  assert(linked.state == "account" and linked.fix == "https://github.com/settings/installations/9", tostring(linked.fix))
end

local function test_reach_finds_a_selected_repository()
  local opts = fake({ { status = 200, body = REPO_REPLY },
    { status = 200, body = '{"installations":[{"id":9,"account":{"id":42},"repository_selection":"selected"}]}' },
    { status = 200, body = '{"repositories":[{"id":7}]}' } }, {})
  local got = assert(GithubDevice.reach("ghu_a", "whilp", "agent", INSTALL, opts))
  assert(got.state == "yes")
end

local function test_reach_refuses_a_name_that_is_no_repository()
  local sent: mut {Sent} = {}
  local opts = fake({}, sent)
  for _, pair in ipairs({ { "a", ".." }, { "a/b", "c" }, { "a", "b?x=1" }, { "", "b" } }) do
    local got, why = GithubDevice.reach("ghu_a", assert(pair[1]), assert(pair[2]), INSTALL, opts)
    assert(got == nil and why.message:find("not a repository", 1, true) ~= nil, tostring(why))
  end
  assert(#sent == 0, "no request is sent")
end
