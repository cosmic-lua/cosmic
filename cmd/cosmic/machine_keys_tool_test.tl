--- The keys that a client gives `cosmic machine`: its programs send a name, and the host gets the key. The machine reaches
--- the test's own server through a proxy of the test, which its environment names. They declare `tool`, as the programs that a
--- machine runs are cosmic.

local Certificate = require("internal.cosmic.relay_certificate")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Factotum = require("cosmic.factotum.srv")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Proxy = require("cosmic.net.proxy")
local Server = require("cosmic.http.server")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/tls", letters = "r" } } }

local EVENT <const> = Shape.record_of("cosmic.machine.Event")
local KEY <const> = "sk-of-the-person-0123456789"

--- Sends a request to the URL of its first word, with a header and its value, and prints what came. A fourth word is a form to post.
local PROGRAM <const> = [==[
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  if args[1] == "input" then
    local fd, _, errno = sys.open(("/proc/%d/fd/0"):format(sys.getppid()), sys.O_RDONLY)
    print(if fd == nil and errno == sys.EACCES then "closed to me" else "open" end)
    return 0
  end
  local got, why = Http.request(if args[4] ~= nil then "POST" else "GET" end, args[1]!, { headers = { [args[2]!] = args[3]! }, body = args[4], timeout_ns = Clock.seconds(20) })
  print(if got ~= nil then tostring(got.status) .. " " .. got.body else tostring(why) end)
  return 0
end
]==]

--- Runs `body` with the environment of a machine whose programs reach a server of the test at each host. `seen` has the
--- credentials that the server got. `answer` may answer a request to the server.
local function with_hosts(tmp: string, body: function(env: {string: string}, seen: {string}), answer?: function(req: Server.Request): Server.Reply?, made?: Certificate.Made, gh_token?: string)
  local seen: mut {string} = {}
  local troubles = assert(Server.serving({
    tls = if made ~= nil then Tls.certs(Tls.static({ made.pair })) else TlsFixture.certs() end,
    handle = function(req: Server.Request): Server.Reply
      local own = if answer ~= nil then answer(req) else nil end
      if own ~= nil then return own end
      local sent = req.headers["authorization"] or req.headers["x-goog-api-key"] or req.headers["x-other"] or "none"
      seen[#seen + 1] = sent
      return { status = 200, body = (req.headers["host"] or "") .. " " .. sent }
    end,
  }, function(server: Net.Address)
    Net.with_loopback(function(conn: Net.Conn)
      Proxy.serve(conn, { dial = function(_: string, _: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(server, { timeout_ns = timeout_ns })
      end })
    end, function(port: integer)
      assert(Fs.write(tmp .. "/get.tl", PROGRAM))
      assert(Fs.write(tmp .. "/ca.pem", if made ~= nil then made.authority else TlsFixture.read("ca.pem") end))
      body({ https_proxy = "http://127.0.0.1:" .. tostring(port), SSL_CERT_FILE = tmp .. "/ca.pem", XDG_CACHE_HOME = tmp .. "/cache", HOME = tmp .. "/home", no_proxy = "other.test", XDG_CONFIG_HOME = "", XDG_STATE_HOME = "", GITHUB_TOKEN = "", GH_TOKEN = gh_token or "" }, seen)
    end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Runs `body` with a machine, and what asks it: a function that sends requests and gives all that came until a program or a refusal ended. `seen` has the
--- credentials that the server got, and `stored` what the machine told to store. `answer` may answer a request to the server.
local function with_machine(tmp: string, body: function(ask: function(...: Machine.Request): string, seen: {string}, stored: {Machine.SignIn}),
                            answer?: function(req: Server.Request): Server.Reply?, made?: Certificate.Made, gh_token?: string)
  local stored: mut {Machine.SignIn} = {}
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local started = Test.cosmic({ "machine" }, { cwd = tmp, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60), env = env })
    local child <close> = assert(Child.start(started.argv, started.options))
    local lines = Stream.lines(assert(child.stdout_stream), 1 << 24)
    body(function(...: Machine.Request): string
      for _, request in ipairs({ ... }) do
        assert(assert(child.stdin_stream):write(assert(Json.encode_any(request)) .. "\n"))
      end
      local said = ""
      while true do
        local line, why = lines:next()
        if line == nil then error(why) end
        assert(line ~= false, "the machine ended")
        local event = assert(Shape.decode_into(line, EVENT.spec))
        if event.sign_in ~= nil then stored[#stored + 1] = event.sign_in! end
        if event.output ~= nil then said = said .. assert(Codec.unbase64(event.output)) end
        if event.error ~= nil then return "refused: " .. event.error end
        if event.exit ~= nil then return said end
      end
    end, seen, stored)
    assert(assert(child.stdin_stream):close())
    assert(assert(child:wait()).code == 0)
  end, answer, made, gh_token)
end

local function get(host: string, header: string, value: string): Machine.Request
  return { id = "get", start = { words = { "get.tl", "https://" .. host .. "/", header, value } } }
end

--- Which requests get the key: those of its host that have its name as the whole credential. The reply that shows it has stars.
local function test_a_key_is_put_in_and_not_told(tmp: string)
  local trusted = ""
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    local name = "key:api.a.test"
    local before = ask(get("api.a.test", "Authorization", "Bearer " .. name))
    assert(before == "200 api.a.test Bearer " .. name .. "\n", before)
    local key: Machine.Request = { id = "", key = { host = "API.a.test", value = KEY } }
    local stars = ("*"):rep(#KEY)
    local put = ask(key, get("api.a.test", "Authorization", "Bearer " .. name))
    assert(put == "200 api.a.test Bearer " .. stars .. "\n" and seen[#seen] == "Bearer " .. KEY, put)
    for _, case in ipairs({
        { "api.a.test", "X-Goog-Api-Key", name, stars },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("me:" .. name), "Basic " .. Codec.base64("me:" .. stars) },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("KEY:api.a.test:"), "Basic " .. Codec.base64(stars .. ":") },
        { "api.a.test", "Authorization", "Bearer Key:API.a.test", "Bearer " .. stars },
        { "api.a.test", "X-Other", name, name },
        { "other.a.test", "Authorization", "Bearer " .. name, "Bearer " .. name },
    }) do
      local said = ask(get(case[1]!, case[2]!, case[3]!))
      assert(said == ("200 %s %s\n"):format(case[1]!, case[4]!), said)
    end
    local told = ask({ id = "sh", start = { words = { "sh", "-c", "env" } } })
    trusted = assert(told:match("SSL_CERT_FILE=([^\n]+)"))
    assert(Fs.stat(trusted) ~= nil)
    assert(told:find(KEY, 1, true) == nil, told)
    local gone = ask({ id = "", key = { host = "api.a.test" } }, get("api.a.test", "Authorization", "Bearer " .. name))
    assert(gone == "200 api.a.test Bearer " .. name .. "\n", gone)
  end)
  assert(Fs.stat(trusted) == nil, "the certificates outlived the machine")
end

--- A program adds a key to the person's own, and spends it at once. The next machine has it, and a key that is gone is not spent.
local function test_the_keys_of_the_person_are_spent(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local name = "Bearer key:api.a.test"
  local get_it = "cosmic get.tl https://api.a.test/ Authorization '" .. name .. "'"
  local function sh(words: string): Machine.Request
    return { id = "sh", start = { words = { "sh", "-c", words } } }
  end
  local function add(host: string, secret: string): string
    return ([[echo 'key {"proto":"header","host":"%s","!key":"%s"}' > /mnt/factotum/ctl; ]]):format(host, secret)
  end
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    local said = ask(sh(get_it .. "; " .. add("api.a.test", KEY) .. get_it .. "; cat /mnt/factotum/ctl"))
    assert(said == "200 api.a.test " .. name .. "\n200 api.a.test Bearer " .. ("*"):rep(#KEY) ..
        '\nkey {"proto":"header","host":"api.a.test","!key":null}\n', said)
    assert(seen[#seen] == "Bearer " .. KEY)
    -- Another program of this computer has the same files at the socket, and the variables in them.
    local other = ask(sh("cmp /mnt/factotum/env /n/factotum/env; env -i PATH=\"$PATH\" XDG_CACHE_HOME=\"$XDG_CACHE_HOME\" cosmic sh -c 'set -a; . /n/factotum/env; cosmic get.tl https://api.a.test/ Authorization \"" .. name .. "\"'; echo \"[$no_proxy]\""))
    assert(other == "200 api.a.test Bearer " .. ("*"):rep(#KEY) .. "\n[]\n", other)
    -- A key of the client comes first.
    local own = "sk-of-the-client-0123456789"
    local first = ask({ id = "", key = { host = "api.a.test", value = own } }, get("api.a.test", "Authorization", name))
    assert(seen[#seen] == "Bearer " .. own, first)
    -- No reply can hide a short key.
    local short = ask(sh(add("b.a.test", "short") .. "cosmic get.tl https://b.a.test/ Authorization 'Bearer key:b.a.test'; cosmic get.tl https://b.a.test/ Authorization mine"))
    assert(short:find('^502 {"message":"the key for b.a.test is not 16 to') ~= nil and short:find("\n200 b.a.test mine\n", 1, true) ~= nil, short)
  end)
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    ask(sh(get_it))
    assert(seen[#seen] == "Bearer " .. KEY, seen[#seen])
    local keys = assert(Factotum.open(tmp .. "/home/.config/cosmic/keys.db"))
    assert(keys:delete("api.a.test") == true)
    assert(keys:close())
    ask(sh(get_it))
    assert(seen[#seen] == name, seen[#seen])
  end)
end

--- The first program of a machine with a disk spends the keys of an encrypted file that the client names, and those of this
--- computer are not in /mnt/factotum. Another program of the client deletes a key while the machine runs. Another key of the file, a part of one and a file
--- that is not encrypted are refused, before any program starts.
local function test_the_keys_of_a_client_are_in_its_own_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local DISK <const>, KEYS <const> = ("d"):rep(32), "\n\0k{" .. ("k"):rep(28)
  local name = "Bearer key:api.a.test"
  local get_it = ("cosmic %s/get.tl https://api.a.test/ Authorization '%s'; "):format(tmp, name)
  local stars = "200 api.a.test Bearer " .. ("*"):rep(#KEY) .. "\n"
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local function start(words: {string}, input: string): Child.Handle
      local started = Test.cosmic({ "machine", table.unpack(words) },
        { cwd = tmp, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
      local child = assert(Child.start(started.argv, started.options))
      assert(assert(child.stdin_stream):write(input))
      return child
    end
    local function ends(child: Child.Handle): Child.Result
      local result = assert(child:wait())
      assert(child:close())
      return result
    end
    local own = (env["HOME"] or "") .. "/.config/cosmic/keys.db"
    local keys = assert(Factotum.open(own))
    assert(keys:add("own.a.test", KEY))
    assert(keys:close())
    local added = ends(start({ "--encrypted", "--keys", "keys.db", "disk.db", "sh", "-c",
      ([[echo 'key {"proto":"header","host":"api.a.test","!key":"%s"}' > /mnt/factotum/ctl; ]]):format(KEY) ..
        get_it .. "cat /mnt/factotum/ctl; ls /n/factotum 2>/dev/null" }, DISK .. KEYS))
    assert(added.stderr == stars .. 'key {"proto":"header","host":"api.a.test","!key":null}\n', added.stderr)
    assert(seen[#seen] == "Bearer " .. KEY)
    assert(assert(Fs.read(tmp .. "/keys.db")):sub(1, 6) ~= "SQLite")

    -- A disk that is not encrypted changes nothing for the keys.
    local machine = start({ "--keys", "keys.db", "plain.db", "sh", "-c",
      get_it .. "{ read id; echo '{}' > /dev/draw/$id/data; head -n 1 /dev/draw/$id/data; } < /dev/draw/clone; " .. get_it }, KEYS)
    local drawn = Stream.lines(assert(machine.stdout_stream)):next()
    assert(drawn is string, "it drew nothing")
    local deletes = start({ "--encrypted", "--keys", "keys.db" }, KEYS .. '{"id":"1","delete":"api.a.test"}\n')
    local told = Stream.lines(assert(deletes.stdout_stream))
    while true do
      local line = told:next()
      assert(line is string, "it did not delete")
      if line:find('"id":"1"', 1, true) ~= nil then
        assert(line:find('"done":true', 1, true) ~= nil, line)
        break
      end
    end
    assert(assert(deletes.stdin_stream):close())
    assert(ends(deletes).code == 0)
    assert(assert(machine.stdin_stream):write(('{"id":"%s","act":{"n":1}}\n'):format(assert(drawn:match('"id":"(%w+)"')))))
    local spent = ends(machine)
    assert(spent.stderr == stars .. '{"n":1}\n200 api.a.test ' .. name .. "\n", spent.stderr)

    for _, case in ipairs({
        { "keys.db", ("x"):rep(32), "the keys: " }, { "keys.db", "short", "no key of the keys" }, { own, KEYS, "not an encrypted database" },
    }) do
      local child = start({ "--keys", case[1]!, "plain.db", "sh", "-c", "echo ran" }, case[2]!)
      assert(assert(child.stdin_stream):close())
      local refused = ends(child)
      assert(refused.code == 5 and refused.stderr!:find(case[3]!, 1, true) ~= nil and refused.stderr!:find("ran\n", 1, true) == nil, refused.stderr)
    end
    assert(ends(start({ "--page", "8100", "--keys", "keys.db" }, "")).code == 2)
  end)
end

--- A machine with a name does not have the keys of the person: a request keeps the name of the key, and no file leads to them, also in
--- a machine that has them. One with no name has those of the machine that it is in.
local function test_a_machine_with_a_name_has_not_the_keys_of_the_person(tmp: string)
  unix_socket.skip_if_refused(tmp)
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local keys = assert(Factotum.open((env["HOME"] or "") .. "/.config/cosmic/keys.db"))
    assert(keys:add("api.a.test", KEY))
    assert(keys:close())
    local function run(input: string, words: {string}): Child.Result
      local started = Test.cosmic({ "machine", table.unpack(words) },
        { cwd = tmp, stdin = "stream", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
      local child <close> = assert(Child.start(started.argv, started.options))
      assert(assert(child.stdin_stream):write(input))
      return assert(child:wait())
    end
    local script = ("cosmic %s/get.tl https://api.a.test/ Authorization 'Bearer key:api.a.test'; ls /mnt/factotum /n/factotum 2>/dev/null; echo $https_proxy >&2"):format(tmp)
    local ran = run("", { "--name", "a", "disk.db", "sh", "-c", script })
    assert(ran.stderr == "200 api.a.test Bearer key:api.a.test\n" .. env["https_proxy"]! .. "\n", ran.stderr)
    assert(seen[#seen] == "Bearer key:api.a.test")
    -- No machine inside gets them either.
    local outer = Test.cosmic({ "machine", "--name", "a" }, { cwd = tmp, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60), env = env })
    local child <close> = assert(Child.start(outer.argv, outer.options))
    assert(assert(child.stdin_stream):write(assert(Json.encode_any({ id = "in", start = { words = { "sh", "-c",
      ("{ until [ -e %s/ended ]; do sleep 0.05; done; } | cosmic machine inner.db sh -c 'ls /mnt/factotum 2>/dev/null; echo ran; echo > %s/ended' 2>&1"):format(tmp, tmp) } } })) .. "\n"))
    local line = Stream.lines(assert(child.stdout_stream)):next()
    assert(line is string and line:find(Codec.base64("ran\n"), 1, true) ~= nil, tostring(line))
  end)
  -- The input of the inner machine stays open until its program has ended.
  with_machine(tmp, function(ask: function(...: Machine.Request): string, _: {string})
    for _, case in ipairs({ { "--name b", "" }, { "--name b --keys k.db", "ctl\n" }, { "--keys k.db", "ctl\n" } }) do
      local said = ask({ id = "sh", start = { words = { "sh", "-c", ("rm -f %s/ended; ls -d /mnt/factotum; { printf %s; until [ -e %s/ended ]; do sleep 0.05; done; } | " ..
        "cosmic machine %s inner.db sh -c 'ls /mnt/factotum 2>/dev/null | grep ctl; echo ran; echo > %s/ended' 2>&1"):format(tmp, ("k"):rep(32), tmp, case[1]!, tmp) } } })
      assert(said == "/mnt/factotum\n" .. case[2]! .. "ran\n", case[1]! .. ": " .. said)
    end
  end)
end

--- A program signs the person in to GitHub, and sees the code alone. The names of both hosts stand for the token at both.
local function test_a_sign_in_by_the_files_is_spent(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local token <const> = "ghu_0123456789abcdef"
  local renewed = 0
  local function sh(words: string): Machine.Request
    return { id = "sh", start = { words = { "sh", "-c", words } } }
  end
  local function github(req: Server.Request): Server.Reply?
    if req.path == "/login/device/code" then
      return { status = 200, body = '{"device_code":"dc-0123456789","user_code":"AB-12","verification_uri":"https://github.com/login/device","interval":1}' }
    elseif req.path == "/login/oauth/access_token" then
      renewed = renewed + 1
      -- The first token ends at once, so that its first use renews it.
      return { status = 200, body = if renewed == 1 then '{"access_token":"ghu_first","expires_in":1,"refresh_token":"ghr_0123456789"}'
        else '{"access_token":"' .. token .. '","expires_in":28800,"refresh_token":"ghr_9876543210"}' end }
    end
    return nil
  end
  local function get_it(host: string, value: string): string
    return "; cosmic get.tl https://" .. host .. "/ Authorization '" .. value .. "'"
  end
  local stars = ("*"):rep(#token)
  local made = assert(Certificate.make({ "github.com", "api.github.com" }))
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    local said = ask(sh("echo \"[$GITHUB_TOKEN]\"; echo github.com > /mnt/factotum/signin; cat /mnt/factotum/signin; grep GITHUB /mnt/factotum/env" ..
        get_it("api.github.com", "Bearer key:api.github.com") .. get_it("github.com", "Basic " .. Codec.base64("x:key:api.github.com"))))
    assert(said == [[
[]
{"host":"github.com","code":"AB-12","url":"https://github.com/login/device"}
{"host":"github.com","signed_in":true}
GITHUB_TOKEN='key:api.github.com'
200 api.github.com Bearer ]] .. stars .. "\n200 github.com Basic " .. Codec.base64("x:" .. stars) .. "\n", said)
    assert(seen[1] == "Bearer " .. token and seen[2] == "Basic " .. Codec.base64("x:" .. token) and renewed == 2, seen[1])
  end, github, made)
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    local said = ask(sh("cosmic get.tl https://api.github.com/ Authorization \"Bearer $GITHUB_TOKEN\""))
    assert(seen[1] == "Bearer " .. token, said)
  end, github, made)
  -- A credential of the person's own is the only one.
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local said = ask(sh("echo \"$GH_TOKEN [$GITHUB_TOKEN]\""))
    assert(said == "mine []\n", said)
  end, github, made, "mine")
end

--- A program cannot open the input of the machine, where the client's keys come.
local function test_a_program_cannot_take_the_input_of_the_machine(tmp: string)
  if not assert(Fs.status("/proc/self/fd")).exists then Test.skip("this system has no /proc") end
  if sys.geteuid() == 0 then Test.skip("root reads the files of every process") end
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local said = ask({ id = "sh", start = { words = { "get.tl", "input" } } })
    assert(said:find("closed to me", 1, true) ~= nil, said)
  end)
end

--- What is no host or no key is refused, and the refusal does not tell it.
local function test_a_key_that_no_header_carries_is_refused(tmp: string)
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local short = ask({ id = "", key = { host = "api.a.test", value = "short" } })
    assert(short:find("^refused: the key for api.a.test is not 16 to") ~= nil and short:find("short", 1, true) == nil, short)
    local address = ask({ id = "", key = { host = "127.0.0.1", value = KEY } })
    assert(address == "refused: a key is for the name of a host, such as api.example.com", address)
  end)
end

--- A service that the test plays: `id.a.test` gives codes and tokens, and `api.a.test` takes them.
local SERVICE <const>: Machine.Service = { name = "Service", host = "api.a.test", code = "https://id.a.test/code", token = "https://id.a.test/token",
  how = "Open the app Service." }
local FORM <const>, SIGNED <const> = "application/x-www-form-urlencoded", "Bearer key:api.a.test"

local function post(path: string, form: string): Machine.Request
  return { id = "post", start = { words = { "get.tl", "https://id.a.test" .. path, "Content-Type", FORM, form } } }
end

--- Returns a server of the service, whose tokens end after `lasts()` seconds. `forms` receives the forms.
local function service(forms: mut {string}, lasts: function(): integer?): function(req: Server.Request): Server.Reply?
  local made = 0
  return function(req: Server.Request): Server.Reply?
    if req.headers["host"] ~= "id.a.test" or req.method ~= "POST" then return nil end
    local form = assert(Stream.read_all(req.body))
    forms[#forms + 1] = form
    if req.path == "/code" then
      return { status = 200, body = '{"device_code":"dc-secret","user_code":"AB-1","verification_uri":"https://a.test/","interval":1}' }
    end
    local ends = lasts()
    if ends == nil then return { status = 400, body = '{"error":"authorization_pending"}' } end
    if ends == -2 then return { status = 503, body = "" } end
    if ends < 0 then return { status = 200, body = '{"error":"bad_refresh_token"}' } end
    made = made + 1
    local more = if ends > 0 then (',"expires_in":%d,"refresh_token":"refresh-secret-%d"'):format(ends, made) else "" end
    return { status = 200, body = ('{"access_token":"token-secret-000%d","token_type":"bearer","scope":"x"%s}'):format(made, more) }
  end
end

--- A program signs in and gets names alone. The token goes to the host of the service, and what is stored gives it to the next machine.
local function test_a_program_signs_in_and_gets_no_token(tmp: string)
  local lasts: integer? = nil
  local forms: mut {string} = {}
  local server = service(forms, function(): integer? return lasts end)
  local last: Machine.SignIn? = nil
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string}, stored: {Machine.SignIn})
    -- Without a sign-in, a read goes without the name, and a change does not go.
    local read = ask({ id = "", service = SERVICE }, get("api.a.test", "Authorization", SIGNED))
    assert(read == "200 api.a.test none\n", read)
    local change = ask({ id = "post", start = { words = { "get.tl", "https://api.a.test/", "Authorization", SIGNED, "x" } } })
    assert(change == '401 {"message":"You are not signed in to Service. Open the app Service."}\n', change)
    assert(#seen == 1, table.concat(seen, ", "))

    local code = ask(post("/code", "client_id=me"))
    assert(code:find('"device_code":"code:AB-1"', 1, true) ~= nil and code:find("secret", 1, true) == nil, code)
    local poll = post("/token", "grant_type=device&device_code=code%3AAB-1&client_id=me")
    local waits = ask(poll)
    assert(waits == '400 {"error":"authorization_pending"}\n', waits)
    assert(forms[2] == "grant_type=device&device_code=dc-secret&client_id=me", forms[2])
    local other = ask(post("/token", "device_code=code%3AOLD&client_id=me"))
    assert(other == '400 {"error":"expired_token"}\n' and #forms == 2, other)
    lasts = 3600
    local got = ask(poll)
    assert(got:find('"access_token":"key:api.a.test"', 1, true) ~= nil and got:find("secret", 1, true) == nil, got)
    local put = ask(get("api.a.test", "Authorization", SIGNED))
    assert(put == "200 api.a.test Bearer " .. ("*"):rep(17) .. "\n" and seen[#seen] == "Bearer token-secret-0001", put)
    last = stored[#stored]
    assert(#stored == 2 and last!.host == "api.a.test" and last!.key == "token-secret-0001")
  end, server)
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string}, stored: {Machine.SignIn})
    ask({ id = "", key = { host = last!.host, value = last!.key } }, { id = "", service = { ...SERVICE, state = last!.state } }, get("api.a.test", "Authorization", SIGNED))
    assert(seen[#seen] == "Bearer token-secret-0001" and #stored == 0, seen[#seen])
  end, server)
end

--- A token that ends soon is renewed before its use. If the service does not answer, a request with a token that has ended says so. If it refuses, the person is not signed in any more. A key that the person typed stays.
local function test_a_token_is_renewed(tmp: string)
  local lasts: integer? = 200
  local forms: mut {string} = {}
  local server = service(forms, function(): integer? return lasts end)
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string}, stored: {Machine.SignIn})
    ask({ id = "", service = SERVICE }, post("/token", "grant_type=x&client_id=me"))
    local use = get("api.a.test", "Authorization", SIGNED)
    ask(use)
    assert(seen[#seen] == "Bearer token-secret-0002" and forms[2] == "grant_type=refresh_token&refresh_token=refresh-secret-1&client_id=me", forms[2])
    assert(stored[#stored]!.key == "token-secret-0002")
    ask({ id = "", key = { host = "api.a.test", value = KEY } }, use)
    assert(seen[#seen] == "Bearer " .. KEY and #forms == 2, "a key of the person's own")
    ask({ id = "", key = { host = "api.a.test", value = "token-secret-0002" } }, use)
    assert(#forms == 3 and seen[#seen] == "Bearer token-secret-0003", seen[#seen])
    ask(post("/code", "client_id=me"))
    ask({ id = "", key = { host = "api.a.test", value = "token-secret-0003" } }, use)
    assert(seen[#seen] == "Bearer token-secret-0004", seen[#seen])
    lasts = 1
    local poll = post("/token", "device_code=code%3AAB-1&client_id=me")
    assert(ask(poll):find('"key:api.a.test"', 1, true) ~= nil, "a renewal keeps the sign-in that waits")
    lasts = -2
    assert(Clock.sleep(Clock.ms(1100)))
    local lost = ask(use)
    assert(lost == '502 {"message":"The sign-in to Service was not renewed: status 503"}\n', lost)
    lasts = 1
    ask(use)
    assert(stored[#stored]!.key == "token-secret-0006" and seen[#seen] == "Bearer token-secret-0006", seen[#seen])
    lasts = -1
    assert(Clock.sleep(Clock.ms(1100)))
    local said = ask(use)
    assert(said == "200 api.a.test none\n" and stored[#stored]!.key == nil, said)
  end, server)
end

--- A service that the client names takes nothing from the person's own key for its host, and a key that cannot be used there
--- does not let a program have the tokens.
local function test_a_service_leaves_the_key_of_the_person(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local forms: mut {string} = {}
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string}, stored: {Machine.SignIn})
    local function add(host: string, secret: string): Machine.Request
      return { id = "sh", start = { words = { "sh", "-c",
        ([[echo 'key {"proto":"header","host":"%s","!key":"%s"}' > /mnt/factotum/ctl]]):format(host, secret) } } }
    end
    assert(ask(add("api.a.test", KEY)) == "" and ask(add("id.a.test", "short")) == "")
    local sent = ask({ id = "", service = SERVICE }, { id = "post", start = { words = { "get.tl", "https://api.a.test/", "Authorization", SIGNED, "x" } } })
    assert(seen[#seen] == "Bearer " .. KEY, sent)
    local code = ask(post("/code", "client_id=me"))
    assert(code:find('"device_code":"code:AB-1"', 1, true) ~= nil and code:find("secret", 1, true) == nil, code)
    assert(#stored == 1 and stored[1]!.key == nil, "the client is told the person's key")
  end, service(forms, function(): integer? return nil end))
end

--- An address that is not one of https is refused, and a state that no machine gave too, without telling it.
local function test_a_service_that_is_none_is_refused(tmp: string)
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local plain = ask({ id = "", service = { ...SERVICE, token = "http://id.a.test/token" } })
    assert(plain:find("^refused: an address of a service is an https URL") ~= nil, plain)
    local state = ask({ id = "", service = { ...SERVICE, state = "state-secret" } })
    local host = ask({ id = "", service = { ...SERVICE, host = "127.0.0.1" } })
    assert(host:find("^refused: a key is for the name of a host") ~= nil, host)
    assert(state == "refused: the state of the sign-in to Service is not one that a machine gave", state)
  end)
end
