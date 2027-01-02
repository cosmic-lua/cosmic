--- The keys of `cosmic machine`: its programs send a name, and the host gets the key. The machine reaches
--- the test's own server through a proxy of the test, which its environment names. They declare `tool`, as the programs that a
--- machine runs are cosmic.

local Certificate = require("internal.cosmic.relay_certificate")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Factotum = require("cosmic.factotum.srv")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Proxy = require("cosmic.net.proxy")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local unix_socket = require("internal.build.unix_socket")
local Poll = require("cosmic.poll")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/tls", letters = "r" } } }

local KEY <const> = "sk-of-the-person-0123456789"

--- Sends a request to the URL of its first word, with a header and its value, and prints what came.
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
  local got, why = Http.get(args[1]!, { headers = { [args[2]!] = args[3]! }, timeout_ns = Clock.seconds(20) })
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

--- Runs `script` in a machine with the variables `env`, and returns what it wrote to standard output.
local function says(tmp: string, env: {string: string}, script: string): string
  local started = Test.cosmic({ "machine", "disk.db", "sh", "-c", "mount /dev/machine/factotum /mnt/factotum; " .. script },
    { cwd = tmp, stdin = "null", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, result.stderr)
  return result.stdout!
end

--- Returns the command that adds the key `secret` for `host`.
local function add(host: string, secret: string): string
  return ([[echo 'key {"proto":"header","host":"%s","!key":"%s"}' > /mnt/factotum/ctl; ]]):format(host, secret)
end

--- Returns the command that sends a request to `host` with a header.
local function get(tmp: string, host: string, header: string, value: string): string
  return ("cosmic %s/get.tl https://%s/ %s '%s'; "):format(tmp, host, header, value)
end

--- Which requests get the key: those of its host that have its name as the whole credential. The reply that shows it has stars.
local function test_a_key_is_put_in_and_not_told(tmp: string)
  unix_socket.skip_if_refused(tmp)
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local name, stars = "key:api.a.test", ("*"):rep(#KEY)
    local script, wanted = add("API.a.test", KEY), ""
    for _, case in ipairs({
        { "api.a.test", "Authorization", "Bearer " .. name, "Bearer " .. stars },
        { "api.a.test", "X-Goog-Api-Key", name, stars },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("me:" .. name), "Basic " .. Codec.base64("me:" .. stars) },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("KEY:api.a.test:"), "Basic " .. Codec.base64(stars .. ":") },
        { "api.a.test", "Authorization", "Bearer Key:API.a.test", "Bearer " .. stars },
        { "api.a.test", "X-Other", name, name },
        { "other.a.test", "Authorization", "Bearer " .. name, "Bearer " .. name },
    }) do
      script = script .. get(tmp, case[1]!, case[2]!, case[3]!)
      wanted = wanted .. ("200 %s %s\n"):format(case[1]!, case[4]!)
    end
    local said = says(tmp, env, script .. "env")
    assert(said:sub(1, #wanted) == wanted, said)
    assert(seen[1] == "Bearer " .. KEY and said:find(KEY, 1, true) == nil, seen[1])
    local trusted = assert(said:match("SSL_CERT_FILE=([^\n]+)"))
    assert(trusted ~= env["SSL_CERT_FILE"] and Fs.stat(trusted) == nil, "the certificates outlived the machine")
  end)
end

--- A program adds a key to the person's own, and spends it at once. The next machine has it, and a key that is gone is not spent.
local function test_the_keys_of_the_person_are_spent(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local name = "Bearer key:api.a.test"
  local get_it = get(tmp, "api.a.test", "Authorization", name)
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local said = says(tmp, env, get_it .. add("api.a.test", KEY) .. get_it .. "cat /mnt/factotum/ctl")
    assert(said == "200 api.a.test " .. name .. "\n200 api.a.test Bearer " .. ("*"):rep(#KEY) ..
        '\nkey {"proto":"header","host":"api.a.test","!key":null}\n', said)
    assert(seen[#seen] == "Bearer " .. KEY)
    -- A program without the variables of the machine has them in a file.
    local other = says(tmp, env, "env -i PATH=\"$PATH\" XDG_CACHE_HOME=\"$XDG_CACHE_HOME\" cosmic sh -c 'set -a; . /mnt/factotum/env; cosmic " .. tmp .. "/get.tl https://api.a.test/ Authorization \"" .. name .. "\"'; echo \"[$no_proxy]\"")
    assert(other == "200 api.a.test Bearer " .. ("*"):rep(#KEY) .. "\n[localhost,127.0.0.1,::1]\n", other)
    -- No reply can hide a short key.
    local short = says(tmp, env, add("b.a.test", "short") .. get(tmp, "b.a.test", "Authorization", "Bearer key:b.a.test") .. get(tmp, "b.a.test", "Authorization", "mine"))
    assert(short:find('^502 {"message":"the key for b.a.test is not 16 to') ~= nil and short:find("\n200 b.a.test mine\n", 1, true) ~= nil, short)
    local keys = assert(Factotum.open(tmp .. "/home/.config/cosmic/keys.db"))
    assert(keys:delete("api.a.test") == true)
    assert(keys:close())
    local gone = says(tmp, env, get_it)
    assert(seen[#seen] == name, gone)
  end)
end

--- Returns the next line that has `text`.
local function line_with(lines: Stream.Lines, text: string): string
  while true do
    local line = lines:next()
    assert(line is string, "no line has " .. text)
    if line:find(text, 1, true) ~= nil then return line end
  end
end

--- The screen of a machine adds and deletes a key by the machine itself.
local function test_a_client_has_the_keys_of_its_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local name = "Bearer key:api.a.test"
  local get_it = ("cosmic %s/get.tl https://api.a.test/ Authorization '%s'; "):format(tmp, name)
  with_hosts(tmp, function(env: {string: string}, _: {string})
    local started = Test.cosmic({ "machine", "--screen", "--keys", "keys.db", "disk.db", "sh", "-c",
      "mount /dev/machine/draw /dev/draw; { read id; echo '{}' > /dev/draw/$id/data; read act < /dev/draw/$id/data; " .. get_it .. "echo '{}' > /dev/draw/$id/data; read act < /dev/draw/$id/data; " .. get_it ..
        "} < /dev/draw/clone" },
      { cwd = tmp, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
    local child = assert(Child.start(started.argv, started.options))
    local input, lines = assert(child.stdin_stream), Stream.lines(assert(child.stdout_stream))
    assert(input:write(("k"):rep(32)))
    assert(line_with(lines, '"keys"') == '{"id":"","keys":{"hosts":[],"id":""}}')
    local id = assert(line_with(lines, '"draw"'):match('"id":"(%w+)"'))
    assert(input:write('{"id":"","keys":{"id":"1","add":{"host":"api.a.test","key":"' .. KEY .. '"}}}\n'))
    assert(line_with(lines, '"keys":{"hosts"'):find('"host":"api.a.test"', 1, true) ~= nil)
    assert(line_with(lines, '"keys"') == '{"id":"","keys":{"done":true,"id":"1"}}')
    assert(input:write(('{"id":"%s","act":{}}\n'):format(id)))
    local _ = line_with(lines, '"draw"')
    assert(input:write('{"id":"","keys":{"id":"2","delete":"api.a.test"}}\n'))
    assert(line_with(lines, '"id":"2"'):find('"done":true', 1, true) ~= nil)
    assert(input:write(('{"id":"%s","act":{}}\n'):format(id)))
    local result = assert(child:wait())
    assert(child:close())
    assert(result.stderr == "200 api.a.test Bearer " .. ("*"):rep(#KEY) .. "\n200 api.a.test " .. name .. "\n", result.stderr)
  end)
  -- One that does not read the answers holds nothing once its input has ended.
  local pipe = assert(sys.pipe())
  local flood = Test.cosmic({ "machine", "--screen", "--keys", "keys.db", "disk.db", "sh", "-c",
    "mount /dev/machine/draw /dev/draw; { read id; while echo '{\"k\":1}'; do :; done > /dev/draw/$id/data; } < /dev/draw/clone" },
    { cwd = tmp, stdin = "stream", stdout = pipe.writer, timeout_ns = Clock.seconds(30) })
  local unread <close> = assert(Child.start(flood.argv, flood.options))
  assert(sys.close(pipe.writer))
  assert(assert(unread.stdin_stream):write(("k"):rep(32)))
  assert(Poll.readable(pipe.reader, Clock.seconds(10)))
  -- The output is full by then.
  assert(Clock.sleep(Clock.seconds(1)))
  assert(assert(unread.stdin_stream):write('{"id":"","keys":{"bad":1}}\n{"id":"","keys":{"id":"1","state":"x"}}\n'))
  assert(assert(unread.stdin_stream):close())
  assert(assert(unread:wait()).code == 128 + sys.SIGKILL)
  assert(sys.close(pipe.reader))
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
      local started = Test.cosmic(words,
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
    local adds = start({ "machine", "--encrypted", "--keys", "keys.db", "disk.db", "sh", "-c",
      ([[mount /dev/machine/factotum /mnt/factotum; echo 'key {"proto":"header","host":"api.a.test","!key":"%s"}' > /mnt/factotum/ctl; ]]):format(KEY) ..
        get_it .. "cat /mnt/factotum/ctl; ls /n 2>/dev/null" }, DISK .. KEYS)
    local told_keys = Stream.lines(assert(adds.stdout_stream))
    local first, second, third = told_keys:next(), told_keys:next(), told_keys:next()
    local added = ends(adds)
    assert(third == false and first == stars:sub(1, -2) and second == 'key {"proto":"header","host":"api.a.test","!key":null}', added.stderr)
    assert(seen[#seen] == "Bearer " .. KEY)
    assert(assert(Fs.read(tmp .. "/keys.db")):sub(1, 6) ~= "SQLite")

    -- A disk that is not encrypted changes nothing for the keys.
    local machine = start({ "machine", "--screen", "--keys", "keys.db", "plain.db", "sh", "-c",
      get_it .. "mount /dev/machine/draw /dev/draw; { read id; echo '{}' > /dev/draw/$id/data; head -n 1 /dev/draw/$id/data; } < /dev/draw/clone; " .. get_it }, KEYS)
    local drawn = line_with(Stream.lines(assert(machine.stdout_stream)), '"draw"')
    local deletes = start({ "keys", "serve", "--encrypted", "keys.db" }, KEYS .. '{"id":"1","delete":"api.a.test"}\n')
    local told = line_with(Stream.lines(assert(deletes.stdout_stream)), '"id":"1"')
    assert(told:find('"done":true', 1, true) ~= nil, told)
    assert(assert(deletes.stdin_stream):close())
    assert(ends(deletes).code == 0)
    assert(assert(machine.stdin_stream):write(('{"id":"%s","act":{"n":1}}\n'):format(assert(drawn:match('"id":"(%w+)"')))))
    local spent = ends(machine)
    assert(spent.stderr == stars .. '{"n":1}\n200 api.a.test ' .. name .. "\n", spent.stderr)

    for _, case in ipairs({
        { "keys.db", ("x"):rep(32), "the keys: " }, { "keys.db", "short", "no key of the keys" }, { own, KEYS, "not an encrypted database" },
    }) do
      local child = start({ "machine", "--keys", case[1]!, "plain.db", "sh", "-c", "echo ran" }, case[2]!)
      assert(assert(child.stdin_stream):close())
      local refused = ends(child)
      assert(refused.code == 5 and refused.stderr!:find(case[3]!, 1, true) ~= nil and refused.stderr!:find("ran\n", 1, true) == nil, refused.stderr)
    end
    assert(ends(start({ "machine", "--page", "8100", "--keys", "keys.db" }, "")).code == 2)
    local moved = ends(start({ "machine", "--encrypted", "--keys", "keys.db" }, ""))
    assert(moved.code == 2 and moved.stderr!:find("cosmic keys serve --encrypted keys.db", 1, true) ~= nil, moved.stderr)
    local short = start({ "keys", "serve", "--encrypted", "keys.db" }, "short")
    assert(assert(short.stdin_stream):close())
    local shorter = ends(short)
    assert(shorter.code == 5 and shorter.stderr!:find("no key of the keys", 1, true) ~= nil, shorter.stderr)
    assert(ends(start({ "keys", "serve" }, "")).code == 2)
    assert(ends(start({ "keys", "serve", "a.db", "b.db" }, "")).code == 2)
    local plain = start({ "keys", "serve", own }, '{"id":"1","delete":"own.a.test"}\n')
    assert(assert(plain.stdin_stream):close())
    local said = ends(plain)
    assert(said.code == 0, said.stderr)
    local left = assert(Factotum.open(own))
    assert(left:delete("own.a.test") == false)
    assert(left:close())
  end)
end

--- A program signs the person in to GitHub, and sees the code alone. The names of both hosts stand for the token at both.
local function test_a_sign_in_by_the_files_is_spent(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local token <const> = "ghu_0123456789abcdef"
  local renewed = 0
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
    return "; cosmic " .. tmp .. "/get.tl https://" .. host .. "/ Authorization '" .. value .. "'"
  end
  local stars = ("*"):rep(#token)
  local made = assert(Certificate.make({ "github.com", "api.github.com" }))
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local said = says(tmp, env, "echo \"[$GITHUB_TOKEN]\"; echo github.com > /mnt/factotum/signin; cat /mnt/factotum/signin; grep GITHUB /mnt/factotum/env" ..
        get_it("api.github.com", "Bearer key:api.github.com") .. get_it("github.com", "Basic " .. Codec.base64("x:key:api.github.com")))
    assert(said == [[
[]
{"host":"github.com","code":"AB-12","url":"https://github.com/login/device"}
{"host":"github.com","signed_in":true}
GITHUB_TOKEN='key:api.github.com'
200 api.github.com Bearer ]] .. stars .. "\n200 github.com Basic " .. Codec.base64("x:" .. stars) .. "\n", said)
    assert(seen[1] == "Bearer " .. token and seen[2] == "Basic " .. Codec.base64("x:" .. token) and renewed == 2, seen[1])
  end, github, made)
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local said = says(tmp, env, "cosmic " .. tmp .. "/get.tl https://api.github.com/ Authorization \"Bearer $GITHUB_TOKEN\"")
    assert(seen[1] == "Bearer " .. token, said)
  end, github, made)
  -- A credential of the person's own is the only one.
  with_hosts(tmp, function(env: {string: string})
    local said = says(tmp, env, "echo \"$GH_TOKEN [$GITHUB_TOKEN]\"")
    assert(said == "mine []\n", said)
  end, github, made, "mine")
end

--- The API of Claude gets an API key and the token of a subscription, each for its own name.
local function test_the_api_of_claude_gets_two_keys(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local token <const> = "sk-ant-oat01-0123456789"
  local function get_it(name: string): string
    return get(tmp, "api.anthropic.com", "Authorization", "Bearer " .. name)
  end
  local made = assert(Certificate.make({ "api.anthropic.com" }))
  with_hosts(tmp, function(env: {string: string}, seen: {string})
    local said = says(tmp, env, add("api.anthropic.com", KEY) .. get_it("key:api.anthropic.com") .. get_it("key:claude.ai") ..
        add("claude.ai", token) .. get_it("key:claude.ai") .. get_it("key:api.anthropic.com") .. "grep CLAUDE /mnt/factotum/env; echo \"[$CLAUDE_CODE_OAUTH_TOKEN]\"")
    assert(table.concat(seen, " ") == ("Bearer %s Bearer key:claude.ai Bearer %s Bearer %s"):format(KEY, token, KEY), said)
    assert(said:find(token, 1, true) == nil and said:find("CLAUDE_CODE_OAUTH_TOKEN='key:claude.ai'\n[]\n", 1, true) ~= nil, said)
    -- The next machine gives its programs the name. A sign-in to GitHub of the person's own does not change that.
    said = says(tmp, { ...env, GH_TOKEN = "mine" }, "echo \"[$CLAUDE_CODE_OAUTH_TOKEN]\"")
    assert(said == "[key:claude.ai]\n", said)
    said = says(tmp, { ...env, CLAUDE_CODE_OAUTH_TOKEN = "mine" }, "echo \"[$CLAUDE_CODE_OAUTH_TOKEN]\"")
    assert(said == "[mine]\n", said)
  end, nil, made)
end

--- A program cannot open the input of the machine, where the keys of a client come.
local function test_a_program_cannot_take_the_input_of_the_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  if not assert(Fs.status("/proc/self/fd")).exists then Test.skip("this system has no /proc") end
  if sys.geteuid() == 0 then Test.skip("root reads the files of every process") end
  with_hosts(tmp, function(env: {string: string})
    -- The machine is the parent of its first program.
    local started = Test.cosmic({ "machine", "disk.db", tmp .. "/get.tl", "input" },
      { cwd = tmp, stdin = "null", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.stdout!:find("closed to me", 1, true) ~= nil, result.stdout! .. result.stderr!)
  end)
end
