--- `cosmic fetch` in process, over [`cosmic.http`]'s scripted transport
--- ([`cmd.cosmic.fetch.Io.script`]: a canned reply per connection, so no test reaches the
--- network), refusals on a local port closed for them, and real https
--- starts against a TLS server of the test's own on loopback. Like
--- cosmic/http_test.tl it declares only loopback (and reads the TLS
--- fixtures), so it is keyed and runs offline. The program run as a process is cmd/cosmic/fetch_tool_test.tl's.

local Array = require("cosmic.array")
local Signal = require("cosmic.signal")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local fetch = require("cmd.cosmic.fetch")
local sys = require("cosmic.sys")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

local url = "http://cosmic.test/data"

local record Ran
  code: integer
  out: string
  err: string
end

--- What `fetch head --json` prints.
local record Head
  status: integer
  url: string
  headers: {string:string}
end
local HEAD <const> = Shape.record_of("Head")

local function reply(status: string, head: string, body?: string): string
  body = body or ""
  return "HTTP/1.1 " .. status .. "\r\n" .. head ..
    "Content-Length: " .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

--- Runs `fetch` with `words` after the verb, over `script`; `fail_out`
--- makes every write to standard output fail.
local function run(words: {string}, script?: {string}, fail_out?: string): Ran
  local argv: mut {string} = { "fetch" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local out: mut {string} = {}
  local err: mut {string} = {}
  local code = fetch.run(argv, {
    script = script,
    out = function(text: string): boolean, string
      if fail_out ~= nil then return false, fail_out end
      out[#out + 1] = text
      return true, ""
    end,
    err = function(line: string) err[#err + 1] = line .. "\n" end,
  })
  return { code = code, out = table.concat(out), err = table.concat(err) }
end

local function test_the_body_goes_to_standard_output()
  local ran = run({ url }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "hello" and ran.err == "", ran.out .. ran.err)
end

local function test_the_body_goes_to_a_file_and_nothing_to_standard_output(tmp: string)
  local path = tmp .. "/got.txt"
  local ran = run({ url, "-o", path }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0, ran.err)
  assert(ran.out == "", ran.out)
  assert(assert(Fs.read(path)) == "hello")
end

--- `-o` a FIFO (or a device, `/dev/null`) takes the body in place, as
--- standard output does: the rename an `-o` file takes would put a
--- regular file where it was. A link to one is refused and left.
local function test_the_body_goes_into_a_fifo_in_place(tmp: string)
  local pipe = tmp .. "/pipe"
  assert(sys.mkfifo(pipe))
  -- A reader that waits for no writer, so the verb's open does not wait.
  local reader = assert(sys.open(pipe, sys.O_RDONLY | sys.O_NONBLOCK))
  local ran = run({ url, "-o", pipe, "--sha256", Hash.hex_sha256("hello") }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "", ran.err)
  assert(assert(sys.read(reader, 16)) == "hello")
  -- Streamed with no digest; with a wrong one, nothing reaches it.
  ran = run({ url, "-o", pipe }, { reply("200 OK", "", "streamed") })
  assert(ran.code == 0, ran.err)
  assert(assert(sys.read(reader, 16)) == "streamed")
  ran = run({ url, "-o", pipe, "--sha256", string.rep("0", 64) }, { reply("200 OK", "", "hello") })
  assert(ran.code == 1 and ran.err:find("sha256 mismatch", 1, true) ~= nil, ran.err)
  local after, _ = sys.read(reader, 16)
  assert(after ~= "hello", "a body that failed its digest reached the FIFO")
  assert(sys.close(reader))
  assert(assert(sys.lstat(pipe)).kind == "fifo", "the FIFO was replaced")
  local link = tmp .. "/null"
  assert(sys.symlink("/dev/null", link))
  local linked = run({ url, "-o", link }, { reply("200 OK", "", "hello") })
  assert(linked.code == 5 and linked.err:find("a link to a character device", 1, true) ~= nil, linked.err)
  assert(assert(sys.lstat(link)).kind == "link", "the link was replaced")
end

local function test_a_matching_digest_delivers_the_body(tmp: string)
  local digest = Hash.hex_sha256("hello")
  local ran = run({ "--sha256", digest:upper(), url }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "hello", ran.err)
  local path = tmp .. "/ok.txt"
  local filed = run({ url, "-o", path, "--sha256", digest }, { reply("200 OK", "", "hello") })
  assert(filed.code == 0, filed.err)
  assert(assert(Fs.read(path)) == "hello")
end

local function test_a_digest_mismatch_names_both_and_sends_nothing(tmp: string)
  local wrong = string.rep("0", 64)
  local right = Hash.hex_sha256("hello")
  local ran = run({ "--sha256", wrong, url }, { reply("200 OK", "", "hello") })
  assert(ran.code == 1, tostring(ran.code))
  assert(ran.out == "", "nothing may be sent before the digest is checked: " .. ran.out)
  assert(ran.err:find(wrong, 1, true) and ran.err:find(right, 1, true), ran.err)
  local path = tmp .. "/never.txt"
  local filed = run({ url, "-o", path, "--sha256", wrong }, { reply("200 OK", "", "hello") })
  assert(filed.code == 1, tostring(filed.code))
  assert(filed.err:find(wrong, 1, true) and filed.err:find(right, 1, true), filed.err)
  assert(not assert(Fs.status(path)).exists, "a failed digest leaves nothing at -o")
  local entries = assert(Fs.list(tmp))
  for _, name in ipairs(entries) do
    assert(not name:find("never", 1, true), "a temporary file was left: " .. name)
  end
end

local function test_a_bad_status_fails_and_names_it(tmp: string)
  local ran = run({ url }, { reply("404 Not Found", "", "<html>no</html>") })
  assert(ran.code == 1, tostring(ran.code))
  assert(ran.out == "", "an error page must not reach a pipe: " .. ran.out)
  assert(ran.err:find("HTTP 404", 1, true), ran.err)
  local path = tmp .. "/page.html"
  local filed = run({ url, "-o", path }, { reply("500 Oops", "", "x") })
  assert(filed.code == 1 and filed.err:find("HTTP 500", 1, true) ~= nil, filed.err)
  assert(not assert(Fs.status(path)).exists)
end

local function test_a_redirect_is_followed()
  local ran = run({ url }, {
    reply("302 Found", "Location: /next\r\n", "moved"),
    reply("200 OK", "", "final"),
  })
  assert(ran.code == 0 and ran.out == "final", ran.err .. ran.out)
end

local function test_a_redirect_loop_fails()
  local script: mut {string} = {}
  for _ = 1, 12 do
    script[#script + 1] = reply("302 Found", "Location: /again\r\n")
  end
  local ran = run({ url }, script)
  assert(ran.code == 5 and ran.out == "", ran.err)
  assert(ran.err:find("cosmic: fetch: ", 1, true) == 1, ran.err)
end

local function test_head_prints_the_status_and_headers()
  local ran = run({ "head", url }, { reply("200 OK", "X-One: 1\r\nA-Two: b\r\n", "body") })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find("^HTTP 200\n"), ran.out)
  assert(ran.out:find("x-one: 1\n", 1, true) and ran.out:find("a-two: b\n", 1, true), ran.out)
  local a_two, x_one = ran.out:find("a-two", 1, true), ran.out:find("x-one", 1, true)
  assert(a_two ~= nil and x_one ~= nil and a_two < x_one, "sorted: " .. ran.out)
  assert(not ran.out:find("body", 1, true), ran.out)
end

local function test_head_json_prints_an_object()
  local ran = run({ "head", "--json", url }, { reply("200 OK", "X-One: 1\r\n", "body") })
  assert(ran.code == 0, ran.err)
  local object, why = HEAD:decode_into(ran.out)
  assert(object ~= nil, tostring(why) .. ": " .. ran.out)
  assert(object.status == 200, ran.out)
  assert(object.url == url, ran.out)
  assert(object.headers["x-one"] == "1", ran.out)
end

local function test_head_prints_then_fails_on_a_bad_status()
  local ran = run({ "head", url }, { reply("404 Not Found", "X-One: 1\r\n") })
  assert(ran.code == 1, tostring(ran.code))
  assert(ran.out:find("^HTTP 404\n"), ran.out)
  assert(ran.err:find("HTTP 404", 1, true), ran.err)
end

local function test_a_bad_url_or_command_line_is_a_usage_error()
  for _, words in ipairs({ -- checked: cast_refused
      { "notaurl" }, { "ftp://example.com/x" }, { "http://" }, { "http://@/" }, { "http://:80/" }, { "http://u:p@:80/x" }, {}, { url, "extra" }, -- checked: literal_needs_type
      { url, "--bogus" }, { url, "--sha256", "abc" }, { url, "--json" },
      { "head", url, "-o", "x" }, { "head" }, { url, "-o", "" },
  } as {{string}}) do
    local ran = run(words, {})
    assert(ran.code == 2, table.concat(words, " ") .. " exited " .. tostring(ran.code) .. ": " .. ran.err)
    assert(ran.out == "" and ran.err:find("cosmic: fetch: ", 1, true) == 1, ran.err)
  end
end

--- A port a listener held and closed, which nothing listens at now.
local function closed_port(): integer
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(listener.address.port)
  assert(listener:close())
  return port
end

local function test_a_refused_connection_fails()
  local refused = "http://127.0.0.1:" .. tostring(closed_port()) .. "/"
  local ran = run({ refused })
  assert(ran.code == 5, tostring(ran.code) .. ran.err)
  assert(ran.out == "" and ran.err:find("cosmic: fetch: " .. refused, 1, true) == 1, ran.err)
end

local function test_a_failed_write_to_standard_output_exits_five()
  local ran = run({ url }, { reply("200 OK", "", "hello") }, "no space left")
  assert(ran.code == 5, tostring(ran.code))
  assert(ran.err:find("standard output: no space left", 1, true), ran.err)
  local head = run({ "head", url }, { reply("200 OK", "") }, "broken pipe")
  assert(head.code == 5, tostring(head.code))
  local verified = run({ "--sha256", Hash.hex_sha256("hello"), url },
    { reply("200 OK", "", "hello") }, "broken pipe")
  assert(verified.code == 5, tostring(verified.code))
end

local function test_credentials_never_reach_a_message_or_the_json(tmp: string)
  local secret = "http://user:hunter2@cosmic.test/data"
  for _, words in ipairs({ { secret }, { secret, "-o", tmp .. "/x" }, -- checked: cast_refused
      { "--sha256", string.rep("0", 64), secret } } as {{string}}) do
    local ran = run(words, { reply("404 Not Found", "", "no") })
    assert(ran.code == 1, ran.err)
    assert(not ran.err:find("hunter2", 1, true) and not ran.err:find("user:", 1, true), ran.err)
    assert(ran.err:find("***@cosmic.test", 1, true), ran.err)
  end
  local mismatch = run({ secret, "-o", tmp .. "/y", "--sha256", string.rep("0", 64) },
    { reply("200 OK", "", "hello") })
  assert(mismatch.code == 1 and not mismatch.err:find("hunter2", 1, true), mismatch.err)
  local json = run({ "head", "--json", secret }, { reply("200 OK", "") })
  assert(json.code == 0 and not json.out:find("hunter2", 1, true), json.out)
  -- libcurl (since 8.23.0) leaves userinfo out of the effective URL, the URL's own and a redirect's
  -- (CVE-2026-94266), so what the JSON shows is without it before `redact_url` sees it.
  assert(json.out:find('"url": "http://cosmic.test/data"', 1, true), json.out)
  local moved = run({ "head", "--json", "http://cosmic.test/data" }, {
    reply("302 Found", "Location: http://user:hunter2@cosmic.test/final\r\n"), reply("200 OK", "") })
  assert(moved.code == 0 and not moved.out:find("hunter2", 1, true), moved.out .. moved.err)
  assert(moved.out:find('"url": "http://cosmic.test/final"', 1, true), moved.out)
  local refused = run({ "http://user:hunter2@127.0.0.1:" .. tostring(closed_port()) .. "/" })
  assert(refused.code == 5 and not refused.err:find("hunter2", 1, true), refused.err)
end

local function test_head_escapes_control_bytes_in_header_values()
  local ran = run({ "head", url }, { reply("200 OK", "X-Evil: a\027[31mb\1c\127d\te\r\n") })
  assert(ran.code == 0, ran.err)
  assert(not ran.out:find("\027", 1, true), "an escape byte reached the terminal")
  assert(ran.out:find("x-evil: a\\x1B[31mb\\x01c\\x7Fd\te\n", 1, true), ran.out)
end

local function test_a_truncated_body_fails_after_what_arrived()
  local cut = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nabc"
  local ran = run({ url }, { cut })
  assert(ran.code == 5, tostring(ran.code) .. ran.err)
  assert(ran.err:find("cosmic: fetch: ", 1, true) == 1, ran.err)
  local verified = run({ "--sha256", string.rep("0", 64), url }, { cut })
  assert(verified.code == 5 and verified.out == "", verified.out .. verified.err)
end

local function test_sha256_on_standard_output_with_a_bad_status_sends_nothing()
  local ran = run({ "--sha256", Hash.hex_sha256("no"), url }, { reply("404 Not Found", "", "no") })
  assert(ran.code == 1 and ran.out == "", ran.out)
  assert(ran.err:find("HTTP 404", 1, true), ran.err)
end

--- Serves b.pem (a leaf for 127.0.0.1 signed by ca.pem) over TLS on
--- loopback, answering each request's path from `replies` (404 where
--- none), and runs `body` with the server's https URL in a task of its run.
local function serving_tls(replies: {string:string}, body: function(base: string))
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ { cert = fixture("b.pem"), key = fixture("b.key") } })),
    on_error = function(_: string) end,
    serve = function(conn: Net.Conn)
      if not conn:handshake() then return end
      local seen = ""
      while not seen:find("\r\n\r\n", 1, true) do
        local chunk, _ = conn:read()
        if chunk == nil or chunk == false then return end
        seen = seen .. chunk
      end
      local path = seen:match("^%u+ (%S+)") or ""
      local _, _ = conn:write(replies[path] or reply("404 Not Found", ""))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local port = assert(Array.at(addresses, 1).port)
      local ok, trouble: boolean, any = pcall(body, "https://127.0.0.1:" .. tostring(port))
      server:stop()
      assert(ok, tostring(trouble))
    end,
  })
end

--- A real https start, trusting ca.pem alone: a redirect to http is
--- refused, named plainly, unless `--allow-downgrade` says otherwise,
--- and one to https is followed.
local function test_a_real_https_start_refuses_a_redirect_to_http_and_follows_one_to_https()
  local trust = { "--roots", "none", "--cacert", "testdata/tls/ca.pem" }
  local function fetched(words: {string}): Ran
    local all: mut {string} = {}
    for _, word in ipairs(trust) do
      all[#all + 1] = word
    end
    for _, word in ipairs(words) do
      all[#all + 1] = word
    end
    return run(all)
  end
  local closed = "127.0.0.1:" .. tostring(closed_port())
  local plain = "http://" .. closed .. "/plain"
  serving_tls({ ["/down"] = reply("302 Found", "Location: " .. plain .. "\r\n") }, function(base: string)
    local refused = fetched({ base .. "/down" })
    assert(refused.code == 5 and refused.out == "", tostring(refused.code) .. " " .. refused.err)
    assert(refused.err:find("refused a redirect from https to http", 1, true) ~= nil, refused.err)
    -- Allowed, the hop is attempted: the closed port refuses it.
    local allowed = fetched({ "--allow-downgrade", base .. "/down" })
    assert(allowed.code == 5 and allowed.err:find("refused a redirect", 1, true) == nil, allowed.err)
    assert(allowed.err:find(closed, 1, true) ~= nil, allowed.err)
  end)
  -- Allowed, to a plaintext server of the run's own, the body arrives.
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local open_url = "http://127.0.0.1:" .. tostring(assert(listener.address.port)) .. "/plain"
  serving_tls({ ["/down"] = reply("302 Found", "Location: " .. open_url .. "\r\n") }, function(base: string)
    local plaintext = Poll.spawn(function()
      local conn = assert(listener:accept())
      local seen = ""
      while not seen:find("\r\n\r\n", 1, true) do
        local chunk, _ = conn:read()
        if chunk == nil or chunk == false then break end
        seen = seen .. chunk
      end
      local _, _ = conn:write(reply("200 OK", "", "plain"))
      local _, _ = conn:close()
    end)
    local followed = fetched({ "--allow-downgrade", base .. "/down" })
    plaintext:cancel()
    assert(followed.code == 0 and followed.out == "plain", tostring(followed.code) .. " " .. followed.err)
  end)
  assert(listener:close())
  serving_tls({
    ["/a"] = reply("302 Found", "Location: /b\r\n"),
    ["/b"] = reply("200 OK", "", "secure"),
  }, function(base: string)
    local ran = fetched({ base .. "/a" })
    assert(ran.code == 0 and ran.out == "secure", tostring(ran.code) .. " " .. ran.err)
  end)
end

local function test_an_https_start_limits_redirects_to_https_unless_allowed()
  local limited = assert(fetch.redirect_protocols("https://example.test/a", false))
  assert(#limited == 1 and limited[1] == "https")
  limited = assert(fetch.redirect_protocols("HTTPS://example.test/a", false))
  assert(#limited == 1 and limited[1] == "https")
  local both = assert(fetch.redirect_protocols("https://example.test/a", true))
  assert(#both == 2 and both[1] == "http" and both[2] == "https")
  assert(fetch.redirect_protocols("http://example.test/a", false) == nil)
end

local function test_a_refused_downgrade_is_named_plainly()
  local curl = 'Protocol "http" is disabled (in redirect)'
  local said = fetch.refusal(curl, { "https" })
  assert(said:find("refused a redirect from https to http", 1, true) ~= nil, said)
  assert(said:find("--allow-downgrade", 1, true) ~= nil, said)
  assert(fetch.refusal(curl, nil) == curl, "a fetch not limited to https says what curl said")
  assert(fetch.refusal("Could not resolve host", { "https" }) == "Could not resolve host")
end

local function test_an_http_redirect_from_an_http_start_is_still_followed()
  local ran = run({ url }, { reply("302 Found", "Location: http://other.test/x\r\n"), reply("200 OK", "", "ok") })
  assert(ran.code == 0 and ran.out == "ok", ran.err)
end

local function test_allow_downgrade_is_a_flag_and_not_a_usage_error()
  local ran = run({ "--allow-downgrade", url }, { reply("200 OK", "", "ok") })
  assert(ran.code == 0 and ran.out == "ok", ran.err)
end

local function test_a_cancelled_download_leaves_no_file_and_fails(tmp: string)
  local path = tmp .. "/got.txt"
  local argv: {string} = { "fetch", url, "-o", path }
  local err: mut {string} = {}
  local code = fetch.run(argv, {
    script = { reply("200 OK", "", string.rep("y", 200000)) },
    out = function(_text: string): boolean, string return true, "" end,
    err = function(line: string) err[#err + 1] = line end,
    cancelled = function(): boolean return true end,
  })
  assert(code == 5, tostring(code))
  assert(table.concat(err):find("interrupted", 1, true) ~= nil, table.concat(err))
  assert(not assert(Fs.status(path)).exists, "the target was created")
  for _, name in ipairs((assert(Fs.list(tmp)))) do
    assert(not name:find("got.txt", 1, true), "left behind: " .. name)
  end
end

--- The guard `-o` holds is closed on every way out, a complaint that
--- raises included: left open, it would hold SIGHUP, SIGINT and SIGTERM for the
--- rest of the process, and a later [`Signal.guard`] would be refused.
local function test_the_guard_is_closed_when_a_complaint_raises(tmp: string)
  local ok, trouble = pcall(fetch.run, { "fetch", url, "-o", tmp .. "/got" }, {
    script = { reply("404 Not Found", "", "no") },
    out = function(_text: string): boolean, string return true, "" end,
    err = function(_line: string) error("stderr is gone") end,
  })
  assert(not ok and tostring(trouble):find("stderr is gone", 1, true) ~= nil, tostring(trouble))
  local guard, why = Signal.guard()
  assert(guard ~= nil, "the guard was left open: " .. tostring(why))
  assert(guard:close())
end

local function sha512_of(text: string): string
  return Codec.hex(Hash.digest("sha512", text))
end

local function test_a_sha256_fragment_verifies_and_refuses(tmp: string)
  local good = Hash.hex_sha256("hello")
  local ran = run({ url .. "#sha256=" .. good }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "hello", ran.err)
  local bad = run({ url .. "#sha256=" .. string.rep("0", 64) }, { reply("200 OK", "", "hello") })
  assert(bad.code == 1 and bad.out == "", bad.err)
  assert(bad.err:find("sha256 mismatch: want " .. string.rep("0", 64) .. ", got " .. good, 1, true), bad.err)
  local path = tmp .. "/frag.txt"
  local filed = run({ url .. "#sha256=" .. good:upper(), "-o", path }, { reply("200 OK", "", "hello") })
  assert(filed.code == 0 and assert(Fs.read(path)) == "hello", filed.err)
end

local function test_a_sha512_fragment_verifies_and_refuses()
  local good = sha512_of("hello")
  local ran = run({ url .. "#sha512=" .. good }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "hello", ran.err)
  local bad = run({ url .. "#sha512=" .. string.rep("0", 128) }, { reply("200 OK", "", "hello") })
  assert(bad.code == 1 and bad.out == "", bad.err)
  assert(bad.err:find("sha512 mismatch: want " .. string.rep("0", 128) .. ", got " .. good, 1, true), bad.err)
  local flagged = run({ "--sha512", good:upper(), url }, { reply("200 OK", "", "hello") })
  assert(flagged.code == 0 and flagged.out == "hello", flagged.err)
end

local function test_a_sha512_alone_checks_a_download_to_a_file(tmp: string)
  local good = sha512_of("hello")
  local path = tmp .. "/only512.txt"
  local filed = run({ "--sha512", good, "-o", path, url }, { reply("200 OK", "", "hello") })
  assert(filed.code == 0 and assert(Fs.read(path)) == "hello", filed.err)
  local other = tmp .. "/wrong512.txt"
  local bad = run({ "--sha512", string.rep("0", 128), "-o", other, url }, { reply("200 OK", "", "hello") })
  assert(bad.code == 1 and bad.err:find("sha512 mismatch", 1, true) ~= nil, bad.err)
  assert(not bad.err:find("sha256", 1, true), bad.err)
  assert(not assert(Fs.status(other)).exists, "the target was created")
end

local function test_the_sum_aliases_work()
  local ran = run({ url .. "#sha256sum=" .. Hash.hex_sha256("hello") }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "hello", ran.err)
  local ran512 = run({ url .. "#sha512sum=" .. sha512_of("hello") }, { reply("200 OK", "", "hello") })
  assert(ran512.code == 0, ran512.err)
  local bad = run({ url .. "#sha256sum=" .. string.rep("1", 64) }, { reply("200 OK", "", "hello") })
  assert(bad.code == 1, bad.err)
end

local function test_the_fragment_never_reaches_the_request_or_a_message()
  local ran = run({ "head", "--json", url .. "#frag" }, { reply("200 OK", "") })
  assert(ran.code == 0, ran.err)
  assert(not ran.out:find("#", 1, true), ran.out)
  local secret = string.rep("a", 64)
  local failed = run({ url .. "#sha256=" .. secret }, { reply("404 Not Found", "", "no") })
  assert(failed.code == 1 and not failed.err:find("#", 1, true) and not failed.err:find(secret, 1, true), failed.err)
  local refused = run({ "http://cosmic.test:notaport/x#sha256=" .. secret }, {})
  assert(not refused.err:find("#", 1, true), refused.err)
end

local function test_a_flag_and_fragment_that_disagree_are_refused_before_any_request()
  local a, b = Hash.hex_sha256("hello"), string.rep("2", 64)
  -- no script: a request would fail as exit 1, not the usage error
  local ran = run({ "--sha256", a, url .. "#sha256=" .. b }, {})
  assert(ran.code == 2 and ran.out == "", tostring(ran.code) .. ran.err)
  assert(ran.err:find("--sha256", 1, true) and ran.err:find("#sha256", 1, true), ran.err)
  assert(ran.err:find(a, 1, true) and ran.err:find(b, 1, true), ran.err)
  local same = run({ "--sha256", a:upper(), url .. "#sha256=" .. a }, { reply("200 OK", "", "hello") })
  assert(same.code == 0 and same.out == "hello", same.err)
  local twice = run({ url .. "#sha256=" .. a .. "&sha256sum=" .. b }, {})
  assert(twice.code == 2, twice.err)
end

local function test_different_algorithms_must_both_match(tmp: string)
  local s256, s512 = Hash.hex_sha256("hello"), sha512_of("hello")
  local ran = run({ "--sha256", s256, url .. "#sha512=" .. s512 }, { reply("200 OK", "", "hello") })
  assert(ran.code == 0 and ran.out == "hello", ran.err)
  local wrong512 = run({ "--sha256", s256, url .. "#sha512=" .. string.rep("0", 128) },
    { reply("200 OK", "", "hello") })
  assert(wrong512.code == 1 and wrong512.out == "" and wrong512.err:find("sha512 mismatch", 1, true) ~= nil, wrong512.err)
  local wrong256 = run({ "--sha512", s512, url .. "#sha256=" .. string.rep("0", 64) },
    { reply("200 OK", "", "hello") })
  assert(wrong256.code == 1 and wrong256.err:find("sha256 mismatch", 1, true) ~= nil, wrong256.err)
  local path = tmp .. "/both.txt"
  local filed = run({ url .. "#sha256=" .. s256, "--sha512", string.rep("0", 128), "-o", path },
    { reply("200 OK", "", "hello") })
  assert(filed.code == 1, filed.err)
  assert(not assert(Fs.status(path)).exists, "the target was created")
  for _, name in ipairs((assert(Fs.list(tmp)))) do
    assert(not name:find("both.txt", 1, true), "left behind: " .. name)
  end
end

local function test_bad_hex_in_a_recognized_fragment_is_a_usage_error()
  for _, fragment in ipairs({ "sha256=abc", "sha256=" .. string.rep("g", 64), "sha256=", -- checked: cast_refused
      "sha512=" .. string.rep("a", 64), "sha256sum=" .. string.rep("a", 65) } as {string}) do
    local ran = run({ url .. "#" .. fragment }, {})
    assert(ran.code == 2 and ran.out == "", fragment .. ": " .. tostring(ran.code) .. ran.err)
    assert(ran.err:find("hex digits", 1, true), ran.err)
  end
  local flag = run({ "--sha512", string.rep("a", 64), url }, {})
  assert(flag.code == 2, flag.err)
end

local function test_an_unrecognized_fragment_is_dropped()
  for _, fragment in ipairs({ "", "section", "a=b", "&&", "shape=1", "egg=x&hashtag", "x#y" } as {string}) do -- checked: cast_refused
    local ran = run({ url .. "#" .. fragment }, { reply("200 OK", "", "hello") })
    assert(ran.code == 0 and ran.out == "hello", fragment .. ": " .. ran.err)
  end
  local mixed = run({ url .. "#egg=x&sha256=" .. Hash.hex_sha256("hello") }, { reply("200 OK", "", "hello") })
  assert(mixed.code == 0, mixed.err)
  local head = run({ "head", url .. "#sha256=" .. Hash.hex_sha256("x") }, { reply("200 OK", "") })
  assert(head.code == 2, head.err)
end

local function test_a_fragment_that_looks_like_a_checksum_is_refused()
  local hex = Hash.hex_sha256("hello")
  for _, fragment in ipairs({ "sha1=abc", "SHA256=" .. hex, "sha-256=" .. hex, "sha256:" .. hex, -- checked: cast_refused
      "sha256", "md5=abc", "Sha512sum=" .. hex, "egg=x&sha256x=1", "checksum=" .. hex } as {string}) do
    -- no script: a request would fail as exit 1, not the usage error
    local ran = run({ url .. "#" .. fragment }, {})
    assert(ran.code == 2 and ran.out == "", fragment .. ": " .. tostring(ran.code) .. ran.err)
    assert(ran.err:find("looks like a checksum", 1, true), ran.err)
  end
end

local function test_download_status_uses_typed_code_instead_of_diagnostic_text(tmp: string)
  local download = Http.download
  Http.download = function(_url: string, _path: string, _opts: Http.Options): (true) | (nil, Failure) -- checked: field_fixed
    return nil, Failure.coded("wording may change", 503)
  end
  local ran = run({ url, "-o", tmp .. "/got" }, {})
  Http.download = download -- checked: field_fixed
  assert(ran.code == 1 and ran.err == "cosmic: fetch: " .. url .. ": HTTP 503\n", ran.err)
  assert(ran.out == "" and #assert(Fs.list(tmp)) == 0)
end

--- `--roots` and `--pin` of a shape the verb cannot use are exit 2 before
--- any request, and a `--cacert` it cannot read is exit 5.
local function test_trust_flags_it_cannot_use_are_usage_errors(tmp: string)
  local record Case
    flag: string
    value: string
  end
  local cases: {Case} = {
    { flag = "--roots", value = "everything" },
    { flag = "--roots", value = "minimal," },
    { flag = "--roots", value = string.rep("a", 63) },
    { flag = "--pin", value = "sha256//short=" },
    { flag = "--pin", value = "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=" },
  }
  for _, case in ipairs(cases) do
    local ran = run({ case.flag, case.value, url }, {})
    assert(ran.code == 2, case.flag .. " " .. case.value .. ": " .. tostring(ran.code) .. " " .. ran.err)
    assert(ran.err:find(case.flag, 1, true) ~= nil, ran.err)
  end
  local unread = run({ "--cacert", tmp .. "/missing.pem", url }, {})
  assert(unread.code == 5 and unread.err:find("--cacert", 1, true) ~= nil, tostring(unread.code) .. " " .. unread.err)
end

--- The trust flags reach the request: a choice that trusts nothing, or a
--- `--cacert` that holds no certificate, fails it (exit 5); a set and
--- pins that can be used leave a plain http fetch as it was.
local function test_trust_flags_reach_the_request(tmp: string)
  local nothing = run({ "--roots", "none", url }, { reply("200 OK", "", "hello") })
  assert(nothing.code == 5 and nothing.err:find("no CA roots to trust", 1, true) ~= nil, nothing.err)
  local junk = tmp .. "/junk.pem"
  assert(Fs.write(junk, "not a certificate"))
  local unread = run({ "--cacert", junk, url }, { reply("200 OK", "", "hello") })
  assert(unread.code == 5 and unread.err:find("opts.ca:", 1, true) ~= nil, unread.err)
  local pin = "sha256//C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M="
  local usable: {{string}} = {
    { "--roots", "minimal" },
    { "--roots", "mozilla" },
    { "--roots", "minimal", "--pin", pin, "--pin", pin },
  }
  for _, words in ipairs(usable) do
    words[#words + 1] = url -- checked: view_written
    local ran = run(words, { reply("200 OK", "", "hello") })
    assert(ran.code == 0 and ran.out == "hello", table.concat(words, " ") .. ": " .. ran.err)
  end
  -- Digests, with or without colons, take the shape whatever they name.
  local digests = run({ "head", "--roots", string.rep("ab:", 31) .. "ab," .. Hash.hex_sha256("x"), url },
    { reply("200 OK", "") })
  assert(digests.code ~= 2, digests.err)
end
