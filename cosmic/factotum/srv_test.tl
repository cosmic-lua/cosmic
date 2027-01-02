--- Keys as files ([`cosmic.factotum.srv`]).

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Directory = require("cosmic.directory")
local Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with the keys of `tmp` and the path of their files.
local function served(tmp: string, body: function(Factotum.Keys, string))
  Poll.run(function()
    local keys = assert(Factotum.open(tmp .. "/deep/keys.db"))
    local files <close> = assert(Directory.serve(tmp .. "/factotum", keys.at))
    body(keys, tmp .. "/factotum")
    files:close()
    assert(keys:close())
  end)
end

--- Returns the line of `ctl` that adds `secret` for `host`.
local function line(host: string, secret: string): string
  return ('key {"proto":"header","host":"%s","!key":"%s"}\n'):format(host, secret)
end

--- Returns the message of the failed write of `text` to `ctl`.
local function refusal(at: string, text: string): string
  local done, why = Fs.write(at .. "/ctl", text)
  assert(done == nil, "ctl took " .. text)
  return why.message
end

--- Returns the message of a request for the key of `host` that fails.
local function unmet(keys: Factotum.Keys, host: string): string
  local secret, why = keys:need(host)
  assert(secret == nil)
  return why.message
end

--- Starts a request for the key of `host`, whose result goes into `got`.
local function asks(keys: Factotum.Keys, host: string, got: mut {string}): Poll.Task
  return Poll.spawn(function()
    local secret, why = keys:need(host)
    got[#got + 1] = if secret ~= nil then secret else "failed: " .. why.message end
  end)
end

--- Returns what `file` has next, or "" at its end.
local function told(file: Fs.File): string
  local part, why = file:read(1000)
  if part == nil then error(why.message) end
  return if part == false then "" else part end
end

local WANTS <const> = '{"proto":"header","host":"a.example"}\n'

local function test_a_key_is_added_and_listed_without_its_secret(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(assert(Fs.read(at .. "/ctl")) == "")
    assert(Fs.write(at .. "/ctl", line("b.example", "sk-b") .. line("A.example:443", "sk a\u{e9}") .. line("a.example:8443", "sk-port")))
    assert(assert(Fs.read(at .. "/ctl")) == [[
key {"proto":"header","host":"a.example","!key":null}
key {"proto":"header","host":"a.example:8443","!key":null}
key {"proto":"header","host":"b.example","!key":null}
]])
    assert(assert(keys:need("a.example")) == "sk a\u{e9}")
    assert(assert(keys:need("a.example:8443")) == "sk-port")
    assert(assert(Fs.read(at .. "/README")):find("needkey", 1, true) ~= nil)
  end)
  assert((assert(Fs.stat(tmp .. "/deep/keys.db")).mode & 0x1ff) == 0x180)
  -- Another run finds them.
  served(tmp, function(keys: Factotum.Keys, _: string)
    assert(assert(keys:need("B.EXAMPLE")) == "sk-b")
  end)
end

local function test_ctl_replaces_and_deletes_no_key(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-first")))
    assert(refusal(at, line("A.example", "sk-second")):find("a.example has a key already", 1, true) ~= nil)
    assert(refusal(at, 'delkey {"host":"a.example"}\n'):find("no such command. Use key", 1, true) ~= nil)
    assert(assert(keys:need("a.example")) == "sk-first")
    assert(keys:delete("A.example") == true)
    assert(keys:delete("a.example") == false)
    assert(assert(Fs.read(at .. "/ctl")) == "")
    -- Another key would take the place of its bytes.
    assert(assert(Fs.read(tmp .. "/deep/keys.db")):find("sk-first", 1, true) == nil)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-second")))
    assert(assert(keys:need("a.example")) == "sk-second")
  end)
end

local function test_an_auth_key_is_only_for_its_control_server(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(Fs.write(at .. "/ctl", 'key {"proto":"tailnet","host":"login.tailscale.com","!key":"tskey-auth-1"}\n'))
    assert(Fs.write(at .. "/ctl", 'key {"proto":"tailnet","host":"head.example:8443","!key":"own"}\n' .. line("a.example", "sk-a")))
    assert(assert(Fs.read(at .. "/ctl")):find('{"proto":"tailnet","host":"controlplane.tailscale.com","!key":null}', 1, true) ~= nil)
    local cases: {string: string | false} = { ["https://controlplane.tailscale.com"] = "tskey-auth-1", ["https://login.tailscale.com/"] = "tskey-auth-1",
      ["https://head.example:8443"] = "own", ["https://head.example"] = false, ["http://controlplane.tailscale.com"] = false,
      ["https://controlplane.tailscale.com@b.example"] = false, ["https://a.example"] = false }
    for server, wanted in pairs(cases) do
      assert(keys:auth_key(server) == wanted, server)
    end
    -- No request of a program gets it.
    assert(keys:find("controlplane.tailscale.com") == false)
    assert(refusal(at, line("controlplane.tailscale.com", "sk-2")):find("has a key already", 1, true) ~= nil)
  end)
  Poll.run(function()
    assert(Factotum.auth_key(tmp .. "/deep/keys.db", "https://controlplane.tailscale.com") == "tskey-auth-1")
    assert(Factotum.auth_key(tmp .. "/none.db", "https://controlplane.tailscale.com") == false)
  end)
  assert(Fs.stat(tmp .. "/none.db") == nil)
end

local function test_a_wrong_line_is_refused_without_its_text(tmp: string)
  served(tmp, function(_: Factotum.Keys, at: string)
    for _, text in ipairs({
        "hush", "key", "key hush", 'key {"!key":"hush"', 'key ["hush"]', 'key {"proto":"header","host":"a.example","key":"hush"}',
        'key {"proto":"header","host":"a.example","!key":"hush","hush":1}', 'key {"proto":"hush","host":"a.example","!key":"hush"}',
        'key {"host":"a.example","!key":"hush"}', 'key {"proto":"header","!key":"hush"}', 'key {"proto":"header","host":"a.example"}',
        'key {"proto":"header","host":"a.example","!key":""}', 'key {"proto":"header","host":"a.example","!key":null}',
        'key {"proto":"header","host":"a.example","!key":"hush\\n"}', 'key {"proto":"header","host":"https://hush/","!key":"hush"}',
        'key {"proto":"header","host":"a.example:","!key":"hush"}', 'key {"proto":"header","host":"a.example:65536","!key":"hush"}',
        'key {"proto":"header","host":"","!key":"hush"}',
    }) do
      assert(refusal(at, text .. "\n"):find("hush", 1, true) == nil, text)
    end
    assert(assert(Fs.read(at .. "/ctl")) == "")
  end)
end

local function test_a_missing_key_fails_at_once_if_nobody_reads_needkey(tmp: string)
  served(tmp, function(keys: Factotum.Keys, _: string)
    assert(unmet(keys, "a.example"):find("there is no key for a.example", 1, true) ~= nil)
  end)
end

local function test_requests_wait_for_the_key_that_needkey_tells_of(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local first <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local one, two = asks(keys, "a.example", got), asks(keys, "A.example:443", got)
    assert(told(first) == WANTS)
    -- One that comes later is told too.
    local second <close> = assert(Fs.open_read(at .. "/needkey"))
    assert(told(second) == WANTS)
    -- Another key does not end the wait, and two requests for one host are one line.
    assert(Fs.write(at .. "/ctl", line("b.example", "sk-b")))
    local other = asks(keys, "c.example", {})
    assert(told(first) == '{"proto":"header","host":"c.example"}\n')
    assert(#got == 0)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-a")))
    assert(one:join())
    assert(two:join())
    assert(table.concat(got, " ") == "sk-a sk-a")
    other:cancel()
    local _, _ = other:join()
    assert(next(keys.missing) == nil)
  end)
end

local function test_a_request_fails_when_the_last_reader_closes_needkey(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local first = assert(Fs.open_read(at .. "/needkey"))
    local second = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(second) == WANTS)
    assert(first:close())
    -- The request runs before the one that is started after it.
    local later = asks(keys, "b.example", {})
    assert(told(second) == '{"proto":"header","host":"b.example"}\n')
    assert(#got == 0 and keys.missing["a.example"] ~= nil)
    later:cancel()
    local _, _ = later:join()
    assert(second:close())
    -- The one that opens it next does not keep the request waiting.
    local third <close> = assert(Fs.open_read(at .. "/needkey"))
    assert(request:join())
    assert(#got == 1 and got[1]!:find("failed: there is no key for a.example", 1, true) == 1)
    local again = asks(keys, "a.example", got)
    assert(told(third) == WANTS)
    again:cancel()
    local _, _ = again:join()
  end)
end

local function test_needkey_is_only_read(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local done, why = Fs.write(at .. "/needkey", "x")
    assert(done == nil and why.errno == sys.EACCES, why!.message)
    assert(next(keys.readers) == nil)
  end)
end

local function test_a_close_fails_the_requests_that_wait(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local reader <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(reader) == WANTS)
    assert(keys:close())
    assert(request:join())
    assert(got[1] == "failed: the database of the keys is closed")
    assert(unmet(keys, "a.example") == "the database of the keys is closed")
    local gone, why = keys:delete("a.example")
    assert(gone == nil and why!.message == "the database of the keys is closed")
    assert(refusal(at, line("a.example", "hush")):find("hush", 1, true) == nil)
  end)
end

local function test_a_key_of_another_process_is_found(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    local reader <close> = assert(Fs.open_read(at .. "/needkey"))
    local got: mut {string} = {}
    local request = asks(keys, "a.example", got)
    assert(told(reader) == WANTS)
    local other = assert(Factotum.open(tmp .. "/deep/keys.db"))
    assert(assert(other.at("ctl", "")).open!({ reads = false, writes = true, appends = false, empties = true })!.write!(line("a.example", "sk-other")))
    assert(other:close())
    assert(refusal(at, line("a.example", "sk-mine")):find("has a key already", 1, true) ~= nil)
    assert(request:join())
    assert(got[1] == "sk-other")
  end)
end

local CODE <const> = '{"device_code":"dc-hush","user_code":"AB-12","verification_uri":"https://github.com/login/device","expires_in":900,"interval":1}'
local TOLD <const> = '{"host":"github.com","code":"AB-12","url":"https://github.com/login/device"}\n'

--- Runs `body` with the keys of `tmp` and the path of their files. GitHub gives `replies` in turn, each a body for status 200, or a
--- status alone or before its body, and then does not answer. `sent` gets the form of each request.
local function signing(tmp: string, replies: mut {string | integer}, body: function(Factotum.Keys, string, {string}))
  Poll.run(function()
    local sent: mut {string} = {}
    local keys = assert(Factotum.open(tmp .. "/keys.db", { request = function(_: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      local form = how.body
      sent[#sent + 1] = url .. " " .. (if form is string then form else "" end)
      -- As a service does, it answers later.
      local _, _ = Clock.sleep(Clock.ms(5))
      if #replies == 0 then return nil, Failure.new("no answer") end
      local reply = table.remove(replies, 1)!
      if reply is integer then return { status = reply, headers = {}, body = "" } end
      local status, rest = reply:match("^(%d+) (.*)$")
      return { status = math.tointeger(tonumber(status)) or 200, headers = {}, body = rest or reply }
    end }))
    local files <close> = assert(Directory.serve(tmp .. "/factotum", keys.at))
    body(keys, tmp .. "/factotum", sent)
    files:close()
    assert(keys:close())
  end)
end

--- Keeps a sign-in to GitHub whose token ends in `seconds`.
local function signed_in(tmp: string, seconds: integer, refresh?: string)
  local db <close> = assert(Sqlite.open(tmp .. "/keys.db", { writable = true }))
  local now = Clock.now_ns() // Clock.seconds(1)
  assert(db:run("INSERT OR REPLACE INTO keys (host, proto, secret) VALUES ('github.com', 'oauth', ?1)",
    { assert(Json.encode({ client = "app", token = "ghu_old", refresh = refresh or Json.null, ends = now + seconds })) }))
end

local function test_a_person_signs_in_by_the_file_signin(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  signing(tmp, { CODE, '{"error":"authorization_pending"}', '{"access_token":"ghu_1","token_type":"bearer","expires_in":28800,"refresh_token":"ghr_1"}' },
    function(keys: Factotum.Keys, at: string, sent: {string})
      assert(assert(Fs.read(at .. "/signin")) == "")
      local needs <close> = assert(Fs.open_read(at .. "/needkey"))
      local got: mut {string} = {}
      local request = asks(keys, "api.github.com", got)
      assert(told(needs) == '{"proto":"oauth","host":"api.github.com"}\n')
      assert(Fs.write(at .. "/signin", "api.github.com\n"))
      local answer <close> = assert(Fs.open_read(at .. "/signin"))
      assert(told(answer) == TOLD and #got == 0)
      assert(told(answer) == '{"host":"github.com","signed_in":true}\n' and told(answer) == "")
      assert(request:join())
      assert(got[1] == "ghu_1" and keys:find("github.com") == "ghu_1")
      assert(sent[1] == "https://github.com/login/device/code client_id=" .. Factotum.GITHUB.client, sent[1])
      assert(sent[3]!:find("device_code=dc-hush", 1, true) ~= nil)
      assert(assert(Fs.read(at .. "/ctl")) == 'key {"proto":"oauth","host":"github.com","!key":null}\n')
      assert(assert(keys:tokens())["GITHUB_TOKEN"] == "key:api.github.com")
      -- No host of the service takes another key, by either file.
      for _, host in ipairs({ "github.com", "api.github.com" }) do
        assert(refusal(at, line(host, "sk-mine")):find("github.com has a key already", 1, true) ~= nil)
        local again, why = Fs.write(at .. "/signin", host)
        assert(again == nil and why.message:find("github.com has a key already", 1, true) ~= nil, why!.message)
      end
      assert(#sent == 3)
      assert(keys:delete("api.github.com") == true and keys:find("github.com") == false)
    end)
end

local function test_a_sign_in_that_cannot_start_fails_the_write(tmp: string)
  signing(tmp, { 503 }, function(keys: Factotum.Keys, at: string, sent: {string})
    for host, expected in pairs({ ["a.example"] = "a sign-in is for github.com", ["a b"] = "the name of a host" }) do
      local done, why = Fs.write(at .. "/signin", host)
      assert(done == nil and why.message:find(expected, 1, true) ~= nil, why!.message)
    end
    assert(#sent == 0)
    local done, why = Fs.write(at .. "/signin", "github.com")
    assert(done == nil and why.message:find("HTTP 503", 1, true) ~= nil, why!.message)
    assert(keys:add("api.github.com", "sk-mine"))
    done, why = Fs.write(at .. "/signin", "github.com")
    assert(done == nil and why.message:find("api.github.com has a key already", 1, true) ~= nil and #sent == 1, why!.message)
  end)
end

local function test_a_newer_sign_in_ends_the_one_that_waits(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  signing(tmp, { CODE, '{"error":"access_denied"}', CODE:gsub("AB", "CD") }, function(keys: Factotum.Keys, at: string, _: {string})
    assert(Fs.write(at .. "/signin", "github.com"))
    local first <close> = assert(Fs.open_read(at .. "/signin"))
    assert(told(first) == TOLD)
    assert(Fs.write(at .. "/signin", "github.com"))
    local part, why = first:read(1000)
    assert(part == nil and why.message:find("a newer sign-in", 1, true) ~= nil, why!.message)
    local second <close> = assert(Fs.open_read(at .. "/signin"))
    -- The person can have the first code, so it is the same one, until the service refuses it.
    assert(told(second) == TOLD)
    part, why = second:read(1000)
    assert(part == nil and why.message:find("cancelled", 1, true) ~= nil, why!.message)
    assert(keys:find("github.com") == false)
    assert(Fs.write(at .. "/signin", "github.com"))
    local third <close> = assert(Fs.open_read(at .. "/signin"))
    assert(told(third):find("CD-12", 1, true) ~= nil)
  end)
end

--- A code gives a token once.
local function test_a_close_waits_for_the_token_of_a_sign_in(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  signing(tmp, { CODE, '{"access_token":"ghu_1","expires_in":28800}' }, function(keys: Factotum.Keys, at: string, sent: {string})
    assert(Fs.write(at .. "/signin", "github.com"))
    while #sent < 2 do
      assert(Clock.sleep(Clock.ms(4)))
    end
    assert(keys:close())
  end)
  signing(tmp, {}, function(keys: Factotum.Keys, _: string, _: {string})
    assert(keys:find("github.com") == "ghu_1")
  end)
end

local function test_a_token_that_comes_after_the_close_fails_the_sign_in(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  signing(tmp, { CODE, '{"access_token":"ghu_1","expires_in":28800}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    local code = assert(keys:start_sign_in("github.com"))
    local why: mut {string} = {}
    local finishing = Poll.spawn(function()
      local _, unfinished = keys:finish_sign_in("github.com", code)
      why[1] = tostring(unfinished)
    end)
    while #sent < 2 do
      assert(Clock.sleep(Clock.ms(4)))
    end
    assert(keys:close())
    assert(finishing:join())
    assert(why[1]!:find("is closed", 1, true) ~= nil, why[1])
  end)
end

local function test_a_sign_in_goes_on_in_the_next_run(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local TOKENS <const> = '{"access_token":"ghu_1","token_type":"bearer"}'
  signing(tmp, { CODE }, function(_: Factotum.Keys, at: string, sent: {string})
    assert(Fs.write(at .. "/signin", "github.com"))
    assert(#sent == 1)
  end)
  signing(tmp, { TOKENS }, function(keys: Factotum.Keys, at: string, sent: {string})
    assert(Fs.write(at .. "/signin", "github.com"))
    local signin <close> = assert(Fs.open_read(at .. "/signin"))
    assert(told(signin) == TOLD and told(signin):find("signed_in", 1, true) ~= nil)
    assert(#sent == 1 and sent[1]!:find("dc-hush", 1, true) ~= nil)
    assert(keys:find("github.com") == "ghu_1" and keys:state("sign-in github.com") == false)
  end)
end

local function test_a_token_is_renewed_once_before_it_ends(tmp: string)
  signing(tmp, { '{"access_token":"ghu_2","expires_in":28800,"refresh_token":"ghr_2"}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    signed_in(tmp, 1000, "ghr_1")
    assert(keys:find("github.com") == "ghu_old" and #sent == 0)
    signed_in(tmp, 200, "ghr_1")
    local got: mut {string} = {}
    local one, two = asks(keys, "github.com", got), asks(keys, "api.github.com", got)
    assert(one:join())
    assert(two:join())
    assert(table.concat(got, " ") == "ghu_2 ghu_2" and #sent == 1, table.concat(got, " "))
    assert(sent[1]:find("refresh_token=ghr_1", 1, true) ~= nil and sent[1]:find("client_id=app", 1, true) ~= nil, sent[1])
    -- A run that keeps its token asks for one that lasts longer, and GitHub does not answer: the one that is there still works.
    assert(keys:find("github.com", 40000) == "ghu_2" and #sent == 2)
    assert(keys:find("github.com", 40000) == "ghu_2" and #sent == 2, "it is asked again at once")
  end)
end

local function test_a_sign_in_goes_when_its_token_ended_and_is_refused(tmp: string)
  signing(tmp, { '429 {"error":"slow","error_description":"ghr_1 is known"}', '{"error":"bad_refresh_token"}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    signed_in(tmp, -1, "ghr_1")
    local got, why = keys:find("github.com")
    assert(got == nil and why.message:find("the sign-in to GitHub is not renewed", 1, true) ~= nil and why.message:find("ghr_1", 1, true) == nil, why!.message)
    assert(assert(keys:hosts())[1] ~= nil)
    assert(keys:find("github.com") == false and #sent == 2)
    assert(#assert(keys:hosts()) == 0)
    signed_in(tmp, -1)
    assert(keys:find("github.com") == false and #sent == 2)
  end)
end

local function test_a_sign_in_ends_with_the_keys(tmp: string)
  signing(tmp, { CODE }, function(keys: Factotum.Keys, at: string, sent: {string})
    local write = Poll.spawn(function()
      local done, why = Fs.write(at .. "/signin", "github.com")
      assert(done == nil and why.message:find("is closed", 1, true) ~= nil, why!.message)
    end)
    while #sent == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(keys:close())
    assert(write:join())
    assert(next(keys.signing) == nil and #sent == 1)
  end)
end

local function test_a_close_during_a_renewal_fails_the_ones_who_wait(tmp: string)
  signing(tmp, { '{"error":"bad_refresh_token"}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    signed_in(tmp, -1, "ghr_1")
    local start = Poll.spawn(function()
      local code, why = keys:start_sign_in("github.com")
      assert(code == nil and why.message:find("is closed", 1, true) ~= nil, why!.message)
    end)
    while #sent == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(keys:close())
    assert(start:join())
  end)
end

local function test_a_cancelled_task_closes_after_the_renewal(tmp: string)
  signing(tmp, { '{"access_token":"ghu_2","expires_in":28800,"refresh_token":"ghr_2"}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    signed_in(tmp, 200, "ghr_1")
    local closer = Poll.spawn(function()
      local got, why = keys:find("github.com")
      assert(got == nil and why.kind == "cancelled")
      assert(keys:close())
    end)
    while #sent == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    closer:cancel()
    assert(closer:join())
    local again = assert(Factotum.open(tmp .. "/keys.db"))
    assert(again:find("github.com") == "ghu_2")
    assert(again:close())
  end)
end

local function test_a_request_of_a_client_gets_the_key_in_place_of_its_name(tmp: string)
  served(tmp, function(keys: Factotum.Keys, at: string)
    assert(Fs.write(at .. "/ctl", line("a.example", "sk-a") .. line("a.example:8443", "sk-port") .. line("c.example", "sk c")))
    local function sent(host: string, value: string): string
      local headers, why = keys:signed(host, "GET", { authorization = value, ["x-other"] = "key:a.example" })
      if headers == nil then return why.message end
      assert(headers["x-other"] == "key:a.example")
      return headers["authorization"] or "none"
    end
    local function basic(text: string): string
      return "Basic " .. Codec.base64(text)
    end
    for _, case in ipairs({
        { "a.example", "Bearer key:a.example", "Bearer sk-a" }, { "A.example:443", "KEY:A.example", "sk-a" },
        { "a.example:8443", "key:a.example:8443", "sk-port" }, { "a.example", basic("me@mail.example:key:a.example"), basic("me@mail.example:sk-a") },
        { "b.example", "key:a.example", "key:a.example" }, { "a.example", "Bearer other", "Bearer other" },
        { "c.example", "key:c.example", "the key for c.example is not of visible ASCII alone, as a header carries it" },
    }) do
      assert(sent(case[1]!, case[2]!) == case[3], case[2]! .. ": " .. sent(case[1]!, case[2]!))
    end
    assert(sent("b.example", "key:b.example"):find("there is no key for b.example", 1, true) ~= nil)
    -- It waits for a key that comes.
    local needkey <close> = assert(Fs.open_read(at .. "/needkey"))
    local waits = Poll.spawn(function() assert(sent("b.example", "key:b.example") == "sk-b") end)
    assert(told(needkey):find("b.example", 1, true) ~= nil)
    assert(keys:add("b.example", "sk-b"))
    assert(waits:join())
    -- Anyone can read what is public, and a change needs the sign-in.
    assert(sent("api.github.com", "Bearer key:github.com") == "none")
  end)
end

--- The API of Claude takes an API key and the token of a subscription, each by its own name.
local function test_the_api_of_claude_has_two_keys(tmp: string)
  served(tmp, function(keys: Factotum.Keys, _: string)
    local function sent(host: string, name: string): string
      local headers, why = keys:signed(host, "POST", { authorization = "Bearer " .. name })
      return if headers == nil then why.message else headers["authorization"]! end
    end
    assert(next(assert(keys:tokens())) == nil)
    assert(keys:add("claude.ai", "sk-ant-oat01-a"))
    assert(assert(keys:tokens())["CLAUDE_CODE_OAUTH_TOKEN"] == "key:claude.ai")
    assert(sent("api.anthropic.com", "key:claude.ai") == "Bearer sk-ant-oat01-a")
    assert(sent("api.anthropic.com", "key:api.anthropic.com"):find("there is no key for api.anthropic.com", 1, true) ~= nil)
    assert(keys:add("api.anthropic.com", "sk-ant-api03-a"))
    assert(sent("api.anthropic.com", "key:claude.ai") == "Bearer sk-ant-oat01-a")
    assert(sent("api.anthropic.com", "key:api.anthropic.com") == "Bearer sk-ant-api03-a")
    assert(sent("claude.ai", "key:api.anthropic.com") == "Bearer key:api.anthropic.com")
    assert(sent("a.example", "key:claude.ai") == "Bearer key:claude.ai")
  end)
end

local function test_a_request_to_github_gets_the_token(tmp: string)
  signing(tmp, {}, function(keys: Factotum.Keys, _: string, _: {string})
    signed_in(tmp, 5000)
    for _, name in ipairs({ "key:github.com", "key:api.github.com" }) do
      assert(assert(keys:signed("api.github.com", "POST", { authorization = name }))["authorization"] == "ghu_old")
    end
    assert(keys:delete("github.com") == true)
    local _, why = keys:signed("api.github.com", "POST", { authorization = "key:github.com" })
    assert(why ~= nil and why.message:find("write api.github.com to the file signin", 1, true) ~= nil)
  end)
end

local function test_all_is_copied_to_an_encrypted_database(tmp: string)
  local key = string.rep("k", 32)
  served(tmp, function(keys: Factotum.Keys, _: string)
    assert(keys:add("a.example", "sk-hush"))
    assert(keys:state("node") == false)
    assert(keys:keep("node", "first") and keys:keep("node", "node-hush") and keys:keep("gone", "x") and keys:keep("gone"))
    assert(keys:copy(tmp .. "/copy.db", key))
    assert(keys:state("node") == "node-hush")
    assert(keys:copy(tmp .. "/copy.db", key) == nil, "a copy takes the place of keys")
  end)
  assert(assert(Fs.read(tmp .. "/copy.db")):find("hush", 1, true) == nil)
  Poll.run(function()
    assert(Factotum.open(tmp .. "/copy.db") == nil)
    local copy = assert(Factotum.open(tmp .. "/copy.db", { key = key }))
    assert(copy:find("a.example") == "sk-hush" and copy:state("node") == "node-hush" and copy:state("gone") == false)
    assert(copy:close())
  end)
end

local function test_a_key_of_one_host_has_no_name_of_another(tmp: string)
  signing(tmp, {}, function(keys: Factotum.Keys, _: string, _: {string})
    assert(keys:add("github.com", "sk-mine"))
    local own, _ = keys:found("github.com")
    assert(own ~= nil and #own == 1 and #own[1]!.names == 1 and #assert(keys:found("api.github.com")) == 0)
    assert(keys:delete("github.com") == true)
    signed_in(tmp, 1000)
    local signed, _ = keys:found("api.github.com")
    assert(signed ~= nil and #signed == 1 and #signed[1]!.names == 2)
    signed_in(tmp, -1, "ghr_1")
    local late, _ = keys:found("api.github.com")
    assert(late ~= nil and late[1]!.value == "" and late[1]!.unfit!:find("is not renewed", 1, true) ~= nil)
  end)
end

local function test_a_renewal_is_kept_when_the_one_who_asked_is_killed(tmp: string)
  signing(tmp, { '{"access_token":"ghu_2","expires_in":28800,"refresh_token":"ghr_2"}' }, function(keys: Factotum.Keys, _: string, sent: {string})
    signed_in(tmp, 200, "ghr_1")
    local request = asks(keys, "github.com", {})
    while #sent == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    request:kill()
    assert(keys:close())
    local again = assert(Factotum.open(tmp .. "/keys.db"))
    assert(again:find("github.com") == "ghu_2")
    assert(again:close())
  end)
end

--- A network that the program is in by itself gets the connections to its hosts, also by plain HTTP. Another host goes to the network of this computer,
--- and a server of this computer is reached without the proxy.
local function test_a_network_of_the_program_takes_its_hosts(tmp: string)
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    return { status = 200, body = req.headers["host"] or "" }
  end }, function(server: Net.Address)
    local keys = assert(Factotum.open(tmp .. "/keys.db"))
    local asked: mut {string} = {}
    local env = assert(keys:proxy(function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      asked[#asked + 1] = host .. ":" .. tostring(port)
      if host ~= "mack" then return nil, NetProxy.outside(host) end
      return Net.connect(server, { timeout_ns = timeout_ns })
    end))
    assert(Env.with("http_proxy", env["http_proxy"], function()
      assert(Env.with("no_proxy", env["no_proxy"], function()
        assert(assert(Http.get("http://mack:8000/", { timeout_ns = Clock.seconds(10) })).body == "mack:8000")
        assert(table.concat(asked, " ") == "mack:8000", table.concat(asked, " "))
        local here = ("127.0.0.1:%d"):format(assert(server.port))
        assert(assert(Http.get("http://" .. here .. "/", { timeout_ns = Clock.seconds(10) })).body == here)
        assert(#asked == 1, asked[2])
        assert(assert(Http.get("http://nobody.invalid/", { timeout_ns = Clock.seconds(10) })).status == 502)
        assert(asked[2] == "nobody.invalid:80", asked[2])
      end))
    end))
    assert(keys:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A computer can have a proxy for https alone. Plain HTTP does not go there.
local function test_plain_http_does_not_go_to_a_proxy_for_https(tmp: string)
  local troubles = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200, body = "direct" }
  end }, function(server: Net.Address)
    -- Nothing answers at port 1.
    assert(Env.with("https_proxy", "http://127.0.0.1:1", function()
      local keys = assert(Factotum.open(tmp .. "/keys.db"))
      local env = assert(keys:proxy())
      assert(Env.with("http_proxy", env["http_proxy"], function()
        local got = assert(Http.get(("http://127.0.0.1:%d/"):format(assert(server.port)), { timeout_ns = Clock.seconds(10) }))
        assert(got.status == 200 and got.body == "direct", got.body)
      end))
      assert(keys:close())
    end))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end
