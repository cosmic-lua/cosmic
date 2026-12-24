--- cosmic.tailnet.admin against a fake transport: each test hands a
--- `request` that records what was sent and answers as Tailscale's API
--- does. No network.

local Admin = require("cosmic.tailnet.admin")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Url = require("cosmic.url")

--- A request the API was sent.
local record Sent
  method: string
  url: string
  headers: {string:string}
  body: string
  classical: boolean
end

--- What the fake answers one request with.
local record Reply
  status: integer
  body: string
  headers?: {string:string}
end

local TOKEN <const> = "tskey-api-SECRET"

--- A client whose `request` answers each request with the next of
--- `replies` and appends what it was sent to `sent`.
local function fake(replies: {Reply}, sent: mut {Sent}, classical?: boolean): Admin.Client
  local function request(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local reply = replies[#sent + 1]
    local given = how.body
    sent[#sent + 1] = { method = method, url = url, headers = how.headers or {}, body = if given is string then given else "" end,
      classical = how.classical == true }
    if reply == nil then return nil, Failure.new("no reply for " .. url) end
    return { status = reply.status, body = reply.body, headers = reply.headers or {} }
  end
  return { token = TOKEN, timeout_ns = Clock.seconds(30), request = request, classical = classical }
end

local API <const> = "https://api.tailscale.com/api/v2"

--- The policy comes as HuJSON, comments and all, with its ETag; a set
--- sends that ETag back as If-Match.
local function test_policy_round_trips_hujson_with_its_etag()
  local text = '// the policy\n{ "acls": [], }\n'
  local sent: mut {Sent} = {}
  local client = fake({
    { status = 200, body = text, headers = { etag = '"e0b2816b418"' } },
    { status = 200, body = text, headers = { etag = '"f1"' } },
  }, sent)
  local policy = assert(Admin.policy(client))
  assert(policy.text == text and policy.etag == '"e0b2816b418"', policy.etag)
  assert(sent[1]!.method == "GET" and sent[1]!.url == API .. "/tailnet/-/acl", sent[1]!.url)
  assert(sent[1]!.headers["Accept"] == "application/hujson")
  assert(sent[1]!.headers["Authorization"] == "Bearer " .. TOKEN)
  local set = assert(Admin.set_policy(client, text, policy.etag))
  assert(set.etag == '"f1"')
  assert(sent[2]!.method == "POST" and sent[2]!.body == text)
  assert(sent[2]!.headers["If-Match"] == '"e0b2816b418"' and sent[2]!.headers["Content-Type"] == "application/hujson")
end

--- A stale ETag fails with what Tailscale said, and the token is in no
--- failure.
local function test_set_policy_refusal_names_what_tailscale_said()
  local _, why = Admin.set_policy(fake({ { status = 412, body = '{"message": "precondition failed, invalid old hash"}' } },
    {}), "{}", '"old"')
  assert(tostring(why):find("POST /tailnet/-/acl: status 412: precondition failed, invalid old hash", 1, true) ~= nil,
    tostring(why))
  local leaky: Admin.Client = { token = TOKEN, timeout_ns = Clock.seconds(1), request = function(_: string, _: string,
                                                                                                 how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return nil, Failure.new("refused " .. tostring((how.headers or {})["Authorization"]))
  end }
  local _, leaked = Admin.policy(leaky)
  assert(tostring(leaked):find("SECRET", 1, true) == nil and tostring(leaked):find("<token>", 1, true) ~= nil,
    tostring(leaked))
  local _, html = Admin.policy(fake({ { status = 502, body = "<html>bad gateway</html>" } }, {}))
  assert(tostring(html):find('status 502: "<html>bad gateway</html>"', 1, true) ~= nil, tostring(html))
end

--- An empty reply passes; failed tests are findings and not ok;
--- warnings alone stay ok; a message with no findings is not ok.
local function test_validate_policy_reads_findings()
  local function check(body: string): Admin.Validation
    local sent: mut {Sent} = {}
    local got = assert(Admin.validate_policy(fake({ { status = 200, body = body } }, sent), "{}"))
    assert(sent[1]!.url == API .. "/tailnet/-/acl/validate" and sent[1]!.body == "{}", sent[1]!.url)
    return got
  end
  assert(check("").ok and check("{}").ok)
  local failed = check('{"message": "test(s) failed", "data": [{"user": "a@example.com", ' ..
      '"errors": ["address \\"2.2.2.2:22\\": want: Drop, got: Accept"]}]}')
  assert(not failed.ok and failed.message == "test(s) failed" and #failed.findings == 1)
  assert(failed.findings[1]!.user == "a@example.com" and failed.findings[1]!.errors[1]!:find("want: Drop", 1, true) ~= nil)
  local warned = check('{"message": "warning(s) found", "data": [{"user": "group:x", "warnings": ["not syncing"]}]}')
  assert(warned.ok and warned.findings[1]!.warnings[1] == "not syncing")
  assert(not check('{"message": "line 3: unexpected token"}').ok)
  -- A file that does not parse may come back as a 400: a finding, not a failure.
  local bad = assert(Admin.validate_policy(fake({ { status = 400, body = '{"message": "line 3: unexpected token"}' } }, {}), "{"))
  assert(not bad.ok and bad.message == "line 3: unexpected token")
  local _, why = Admin.validate_policy(fake({ { status = 400, body = "<html></html>" } }, {}), "{")
  assert(tostring(why):find("status 400", 1, true) ~= nil, tostring(why))
end

--- A policy refused for failing tests names each failing test.
local function test_set_policy_names_failing_tests()
  local _, why = Admin.set_policy(fake({ { status = 400, body = '{"message": "test(s) failed", "data": ' ..
      '[{"user": "a@example.com", "errors": ["address \\"2.2.2.2:22\\": want: Drop, got: Accept"]}]}' } }, {}), "{}")
  assert(tostring(why):find('status 400: test(s) failed; a@example.com: address "2.2.2.2:22": want: Drop', 1, true) ~= nil,
    tostring(why))
end

--- The client's tailnet reaches every typed call's path; one that
--- would leave its place in the path raises.
local function test_tailnet_names_the_path()
  local sent: mut {Sent} = {}
  local faked = fake({ { status = 200, body = '{"vipServices": []}' } }, sent)
  local client: Admin.Client = { token = TOKEN, timeout_ns = faked.timeout_ns, request = faked.request,
    tailnet = "example.com" }
  assert(#assert(Admin.services(client)) == 0)
  assert(sent[1]!.url == API .. "/tailnet/example.com/services", sent[1]!.url)
  local other: Admin.Client = { token = TOKEN, timeout_ns = faked.timeout_ns, request = faked.request, tailnet = "a/b" }
  local raised, err = pcall(function() local _, _ = Admin.services(other) end)
  assert(not raised and tostring(err):find("not a tailnet", 1, true) ~= nil, tostring(err))
end

--- Devices read their fields by Tailscale's names; tags and
--- authorization post the bodies the API takes.
local function test_devices_are_read_and_changed()
  local sent: mut {Sent} = {}
  local client = fake({
    { status = 200, body = assert(Json.encode({ devices = Json.array({ {
      nodeId = "nABC", id = "123", name = "wiki.example.ts.net", hostname = "wiki",
      addresses = Json.array({ "100.64.0.1", "fd7a::1" }), tags = Json.array({ "tag:wiki" }), os = "linux",
      authorized = true, connectedToControl = true, keyExpiryDisabled = true,
    } }) })) },
    { status = 200, body = "" },
    { status = 200, body = "" },
    { status = 200, body = "" },
  }, sent)
  local devices = assert(Admin.devices(client))
  assert(#devices == 1 and devices[1]!.id == "nABC" and devices[1]!.tags[1] == "tag:wiki" and devices[1]!.connected and
      devices[1]!.authorized and devices[1]!.key_expiry_disabled and devices[1]!.last_seen == nil)
  assert(sent[1]!.url == API .. "/tailnet/-/devices", sent[1]!.url)
  assert(Admin.set_tags(client, "nABC", { "tag:wiki", "tag:web" }))
  assert(sent[2]!.url == API .. "/device/nABC/tags" and sent[2]!.headers["Content-Type"] == "application/json")
  local tags = Json.array_of(assert(Json.decode_object(sent[2]!.body))["tags"])
  assert(tags ~= nil and #tags == 2 and tags[2] == "tag:web", sent[2]!.body)
  assert(Admin.authorize(client, "nABC", false))
  assert(assert(Json.decode_object(sent[3]!.body))["authorized"] == false, sent[3]!.body)
  assert(Admin.delete_device(client, "nABC"))
  assert(sent[4]!.method == "DELETE" and sent[4]!.url == API .. "/device/nABC")
  -- An ID that would leave its place in the path is refused, unsent.
  local _, why = Admin.delete_device(client, "../tailnet/-/acl")
  assert(tostring(why):find("not a device ID", 1, true) ~= nil and #sent == 4, tostring(why))
end

--- An auth key asks for its capabilities and returns its secret once.
local function test_create_auth_key_returns_the_secret()
  local sent: mut {Sent} = {}
  local client = fake({ { status = 200, body = '{"id": "k1", "key": "tskey-auth-k1-xyz", "created": "2026-12-20T00:00:00Z", ' ..
      '"expires": "2027-03-20T00:00:00Z", "capabilities": {"devices": {"create": {"reusable": false, ' ..
      '"ephemeral": true, "preauthorized": true, "tags": ["tag:hub"]}}}}' } }, sent)
  local key = assert(Admin.create_auth_key(client, { description = "hub on mack", ephemeral = true,
    preauthorized = true, tags = { "tag:hub" }, expiry_seconds = 3600 }))
  assert(key.id == "k1" and key.key == "tskey-auth-k1-xyz" and key.ephemeral and key.tags[1] == "tag:hub")
  assert(sent[1]!.method == "POST" and sent[1]!.url == API .. "/tailnet/-/keys")
  local body = assert(Json.decode_object(sent[1]!.body))
  local create = Json.object_of((Json.object_of((Json.object_of(body["capabilities"]) or {})["devices"]) or {})["create"])
  assert(create ~= nil and create["ephemeral"] == true and create["reusable"] == false, sent[1]!.body)
  assert(body["expirySeconds"] == 3600 and body["description"] == "hub on mack" and body["keyType"] == "auth")
end

--- A Service is put by name with its ports and tags, and read back
--- with its addresses; its hosts and their approval go by device.
local function test_services_are_defined_and_approved()
  local sent: mut {Sent} = {}
  local stored = '{"name": "svc:hub-nts", "addrs": ["100.100.1.2", "fd7a::2"], "ports": ["tcp:443"], ' ..
    '"tags": ["tag:hub"]}'
  local client = fake({
    { status = 200, body = stored },
    { status = 200, body = '{"vipServices": [' .. stored .. ']}' },
    { status = 200, body = '{"hosts": [{"nodeId": "nMACK", "approvalLevel": "not-approved", "configured": "ready"}]}' },
    { status = 200, body = '{"approved": true, "autoApproved": false}' },
  }, sent, true)
  local service = assert(Admin.put_service(client, { name = "svc:hub-nts", ports = { "tcp:443" }, tags = { "tag:hub" },
    display_name = "hub: NTS" }))
  assert(service.addrs ~= nil and service.addrs[1] == "100.100.1.2")
  assert(sent[1]!.method == "PUT" and sent[1]!.url == API .. "/tailnet/-/services/svc:hub-nts", sent[1]!.url)
  local body = assert(Json.decode_object(sent[1]!.body))
  assert(body["name"] == "svc:hub-nts" and body["displayName"] == "hub: NTS" and body["addrs"] == nil and body["comment"] == nil, sent[1]!.body)
  local all = assert(Admin.services(client))
  assert(#all == 1 and all[1]!.name == "svc:hub-nts")
  local hosts = assert(Admin.service_hosts(client, "svc:hub-nts"))
  assert(#hosts == 1 and hosts[1]!.id == "nMACK" and hosts[1]!.approval == "not-approved" and
      hosts[1]!.configured == "ready")
  assert(Admin.approve_service(client, "svc:hub-nts", "nMACK", true))
  assert(sent[4]!.url == API .. "/tailnet/-/services/svc:hub-nts/device/nMACK/approved", sent[4]!.url)
  -- `classical` reaches every request.
  for _, s in ipairs(sent) do
    assert(s.classical, s.url)
  end
  local _, why = Admin.put_service(client, { name = "hub", ports = { "tcp:443" } })
  assert(tostring(why):find("not a Service name", 1, true) ~= nil and #sent == 4, tostring(why))
end

--- The admin client checks a Service's name as the node does: a name
--- the node takes is sent, and one it refuses is never.
local function test_service_names_are_the_nodes()
  local sent: mut {Sent} = {}
  local client = fake({ { status = 200, body = '{"name": "svc:Hub-2"}' } }, sent)
  local service = assert(Admin.service(client, "svc:Hub-2"))
  assert(service.name == "svc:Hub-2" and sent[1]!.url == API .. "/tailnet/-/services/svc:Hub-2", sent[1]!.url)
  for _, name in ipairs({ "svc:hub-", "svc:" .. string.rep("a", 64), "svc:a.b" }) do
    local none, why = Admin.service(client, name)
    assert(none == nil and tostring(why):find("not a Service name", 1, true) ~= nil and #sent == 1, name)
  end
end

--- An OAuth client trades its credentials, in the form, for an access
--- token; a refusal names neither.
local function test_oauth_token_trades_client_credentials()
  local sent: mut {Sent} = {}
  local client = fake({ { status = 200, body = '{"access_token": "tskey-api-short", "token_type": "Bearer", ' ..
      '"expires_in": 3600, "scope": "services policy_file:read"}' } }, sent)
  local token = assert(Admin.oauth_token("kID", "tskey-client-kID-SECRET", { timeout_ns = Clock.seconds(30),
    request = client.request, scopes = { "services", "policy_file:read" }, tags = { "tag:hub" }, classical = true }))
  assert(token.token == "tskey-api-short" and token.expires_in_seconds == 3600 and #token.scopes! == 2)
  assert(sent[1]!.method == "POST" and sent[1]!.url == API .. "/oauth/token", sent[1]!.url)
  assert(sent[1]!.classical, "classical did not reach the token request")
  local form = assert(Url.decode_query(sent[1]!.body))
  assert(Url.query_first(form, "grant_type") == "client_credentials" and Url.query_first(form, "client_id") == "kID" and
      Url.query_first(form, "client_secret") == "tskey-client-kID-SECRET" and
      Url.query_first(form, "scope") == "services policy_file:read" and Url.query_first(form, "tags") == "tag:hub",
    sent[1]!.body)
  local _, why = Admin.oauth_token("kID", "tskey-client-kID-SECRET", { timeout_ns = Clock.seconds(1),
    request = fake({ { status = 401, body = '{"error": "invalid_client"}' } }, {}).request })
  assert(tostring(why):find("invalid_client", 1, true) ~= nil and tostring(why):find("SECRET", 1, true) == nil,
    tostring(why))
end

--- `call` reaches any path as JSON, on the client's own tailnet and API
--- root.
local function test_call_reaches_the_rest_of_the_api()
  local sent: mut {Sent} = {}
  local faked = fake({ { status = 200, body = '{"dns": ["1.1.1.1"]}' } }, sent)
  local client: Admin.Client = { token = TOKEN, timeout_ns = faked.timeout_ns, request = faked.request,
    tailnet = "example.com", api = "https://api.test/api/v2/" }
  local value, why = Admin.call(client, "GET", "/tailnet/example.com/dns/nameservers")
  assert(value ~= nil, tostring(why))
  local got = Json.object_of(value)
  assert(got ~= nil and Json.array_of(got["dns"]) ~= nil)
  assert(sent[1]!.url == "https://api.test/api/v2/tailnet/example.com/dns/nameservers", sent[1]!.url)
end

--- One device, one Service and the keys read by ID or name; deletes go
--- to the same paths.
local function test_reads_and_deletes_by_id()
  local sent: mut {Sent} = {}
  local client = fake({
    { status = 200, body = '{"nodeId": "nABC", "name": "wiki.example.ts.net", "lastSeen": "2026-12-20T05:00:00Z", ' ..
        '"keyExpiryDisabled": true, "expires": "0001-01-01T00:00:00Z"}' },
    { status = 200, body = '{"name": "svc:wiki", "ports": ["tcp:443"]}' },
    { status = 200, body = '{"keys": [{"id": "k1", "keyType": "api", "created": "2026-12-20T00:00:00Z"}]}' },
    { status = 200, body = "" },
    { status = 200, body = "" },
  }, sent)
  local device = assert(Admin.device(client, "nABC"))
  assert(device.id == "nABC" and device.last_seen == "2026-12-20T05:00:00Z" and not device.connected and
      device.expires == nil)
  assert(sent[1]!.url == API .. "/device/nABC", sent[1]!.url)
  local service = assert(Admin.service(client, "svc:wiki"))
  assert(service.ports[1] == "tcp:443" and sent[2]!.url == API .. "/tailnet/-/services/svc:wiki")
  local keys = assert(Admin.keys(client))
  assert(#keys == 1 and keys[1]!.kind == "api" and keys[1]!.key == nil)
  assert(Admin.delete_key(client, "k1"))
  assert(sent[4]!.method == "DELETE" and sent[4]!.url == API .. "/tailnet/-/keys/k1", sent[4]!.url)
  assert(Admin.delete_service(client, "svc:wiki"))
  assert(sent[5]!.method == "DELETE" and sent[5]!.url == API .. "/tailnet/-/services/svc:wiki", sent[5]!.url)
end

--- An API root in the clear is refused before a request carries the
--- token or the client secret, and the refusal names no userinfo; http
--- to a loopback address is not refused.
local function test_an_api_root_in_the_clear_is_refused()
  for _, api in ipairs({ "http://api.test/api/v2", "HTTP://api.test", "ftp://api.test", "not a url",
      "http://127.0.0.1@evil.test/api/v2", "http://localhost:8080", "http://user:hunter2@api.test" }) do
    local sent: mut {Sent} = {}
    local faked = fake({ { status = 200, body = "{}" } }, sent)
    local client: Admin.Client = { token = TOKEN, timeout_ns = faked.timeout_ns, request = faked.request, api = api }
    local value, why = Admin.call(client, "GET", "/tailnet/-/devices")
    assert(value == nil and #sent == 0, api)
    assert(tostring(why):find("not https", 1, true) ~= nil and tostring(why):find("hunter2", 1, true) == nil,
      tostring(why))
    local token, refused = Admin.oauth_token("kID", "tskey-client-kID-SECRET",
      { timeout_ns = Clock.seconds(1), request = faked.request, api = api })
    assert(token == nil and #sent == 0 and tostring(refused):find("SECRET", 1, true) == nil, tostring(refused))
  end
  for _, api in ipairs({ "http://127.0.0.1:8080/api/v2", "http://[::1]:8080/api/v2", "http://[::ffff:127.0.0.1]/api/v2" }) do
    local sent: mut {Sent} = {}
    local faked = fake({ { status = 200, body = "{}" } }, sent)
    local client: Admin.Client = { token = TOKEN, timeout_ns = faked.timeout_ns, request = faked.request, api = api }
    local value, why = Admin.call(client, "GET", "/tailnet/-/devices")
    assert(value ~= nil, tostring(why))
    assert(sent[1]!.url == api .. "/tailnet/-/devices", sent[1]!.url)
  end
end
