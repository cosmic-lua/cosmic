--- cosmic.http.wire's reading of a request, case by case: what it
--- takes and what it refuses, with the status the server sends.

local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local wire = require("cosmic.http.wire")
local raw_fields = require("internal.cosmic.fields")
local type Failure = require("cosmic.failure")
local Failures = require("cosmic.failure")

local DATE <const> = "Thu, 01 Jan 1970 00:00:00 GMT"

local LIMITS <const>: wire.Limits = { head_bytes = 1024, body_bytes = 100, line_bytes = 1024, max_headers = 100 }

--- Why [`wire.check`] refuses `reply`, "" where it does not.
local function trouble_of(reply: wire.Reply): string
  local ok, why = wire.check(reply)
  if ok then return "" end
  return tostring(why)
end

--- What reading `text` as one request's head gives.
local function read(text: string, limits?: wire.Limits): (wire.Head) | (nil, wire.Refusal)
  return wire.read_head(wire.input(Stream.from_string(text)), limits or LIMITS)
end

--- What reading `text` is refused with, failing where it is not.
local function refused(text: string, limits?: wire.Limits): wire.Refusal
  local head, refusal = read(text, limits)
  if head ~= nil then error("taken: " .. text) end
  return refusal
end

--- The status reading `text` is refused with, failing where it is not.
local function refusal(text: string, limits?: wire.Limits): integer
  return refused(text, limits).status
end

--- One header-line writer: headers in name order, a skipped name left
--- out in any case, a list as one line per element, and lines checked.
local function test_header_lines_are_ordered_checked_and_written()
  local lines = wire.lines({ b = "2", ["Set-Cookie"] = { "x=1", "y=2" }, ["CONTENT-LENGTH"] = "9", a = "1" },
    "content-length")
  local out: mut {string} = {}
  wire.write_lines(out, lines)
  assert(table.concat(out, "|") == "Set-Cookie: x=1|Set-Cookie: y=2|a: 1|b: 2", table.concat(out, "|"))
  assert(wire.lines_trouble(lines))
  local fine, why = wire.lines_trouble({ { name = "a", value = "1" }, { name = "b c", value = "2" } })
  assert(fine == nil and tostring(why):find("its name is no token", 1, true) ~= nil, tostring(why))
  fine, why = wire.lines_trouble({ { name = "a", value = { "ok", "1\r\n2" } } })
  assert(fine == nil and tostring(why):find("control byte", 1, true) ~= nil, tostring(why))
  assert(wire.length_of("007") == 7 and wire.length_of(("0"):rep(30) .. "1") == 1)
  assert(wire.length_of(("9"):rep(19)) == nil and wire.length_of("x") == nil and wire.length_of({ "1" }) == nil)
end

local function test_the_three_target_forms_are_read()
  local origin = assert(read("GET /a/b%20c?x=1&y HTTP/1.1\r\nHost: h\r\n\r\n"))
  assert(origin.path == "/a/b%20c" and origin.query == "x=1&y", origin.path)
  local absolute = assert(read("GET http://H.test:8080?q HTTP/1.1\r\nHost: h\r\n\r\n"))
  assert(absolute.path == "/" and absolute.query == "q", absolute.path)
  assert(absolute.headers["host"] == "h.test:8080", absolute.headers["host"])
  local v6 = assert(read("GET http://[::1]/ HTTP/1.1\r\nHost: h\r\n\r\n"))
  assert(v6.headers["host"] == "[::1]", v6.headers["host"])
  assert(absolute.target == "http://H.test:8080?q")
  local star = assert(read("OPTIONS * HTTP/1.1\r\nHost: h\r\n\r\n"))
  assert(star.path == "*" and star.query == "")
  assert(refusal("GET * HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
  assert(refusal("CONNECT h.test:443 HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
  assert(refusal("GET ftp://h/ HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
  assert(refusal("GET http://u@h/ HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
  assert(refusal("GET /a#b HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
end

--- A Host is a host and a port or none, so that a proxy in front and
--- the app read it alike; an absolute-form target's host is held to the
--- same.
local function test_a_host_that_is_no_host_and_port_is_refused()
  for _, host in ipairs({ "h", "h.test:8080", "H.Test", "[::1]", "[::1]:8443", "10.0.0.1:80", "a-b_c~d", "h:",
      "h:65535", "[2001:db8::1]:443", "h:0000080", "h:0" }) do
    local got = read("GET / HTTP/1.1\r\nHost: " .. host .. "\r\n\r\n")
    assert(got ~= nil and got.headers["host"] == host, host)
  end
  assert(assert(read("GET / HTTP/1.0\r\nHost:\r\n\r\n")).headers["host"] == "")
  for _, host in ipairs({ "a, b", "a,b", "evil.test/x?y", "u@h", "h:80:80", "h:123456", "%31.2.3.4", "h h",
      "[::1", "[::1]x", ":80", "h:99999", "h:65536", "[:::]", "[.]", "[a]", "[1:2]", "caf\xc3\xa9.test",
      "a]b", "h]:80", "h:8a", "h:00065536", "h::", "::1" }) do
    assert(refusal("GET / HTTP/1.1\r\nHost: " .. host .. "\r\n\r\n") == 400, host)
  end
  assert(refusal("GET http://%31.2.3.4/ HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
end

--- Repeated Cookie headers are joined as RFC 6265 5.4 has pairs,
--- every other repeated header with a comma.
local function test_repeated_cookie_headers_are_joined_with_semicolons()
  local got = assert(read("GET / HTTP/1.1\r\nHost: h\r\nCookie: a=1\r\nAccept: x\r\nCookie: b=2\r\nAccept: y\r\n\r\n"))
  assert(got.headers["cookie"] == "a=1; b=2", got.headers["cookie"])
  assert(got.headers["accept"] == "x, y", got.headers["accept"])
end

--- Blank lines before the request line are passed over, and repeated
--- headers are joined.
local function test_blank_lines_are_passed_over_and_repeats_joined()
  local got = assert(read("\r\n\r\nGET / HTTP/1.1\r\nHost: h\r\nAccept: a\r\naccept:  b \r\n\r\n"))
  assert(got.headers["accept"] == "a, b", got.headers["accept"])
  assert(got.headers["host"] == "h")
  assert(got.length == 0 and not got.chunked and not got.close)
end

--- A head's lines end in CRLF alone. A proxy before the server that
--- ends a line only at CRLF would read `X: y\nTransfer-Encoding:
--- chunked` as one header, where a server taking the bare LF reads a
--- second, and the two would frame the body differently.
local function test_a_bare_lf_or_cr_in_a_head_is_400()
  for _, bare in ipairs({
      "GET / HTTP/1.1\nHost: h\r\n\r\n",
      "GET / HTTP/1.1\r\nHost: h\n\r\n",
      "GET / HTTP/1.1\r\nHost: h\r\n\n",
      "\nGET / HTTP/1.1\r\nHost: h\r\n\r\n",
      "POST / HTTP/1.1\r\nHost: h\r\nX: y\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
      "GET / HTTP/1.1\r\nHost: h\r\nA: b\rc\r\n\r\n",
      "GET / HTTP/1.1\r\r\nHost: h\r\n\r\n",
  }) do
    assert(refusal(bare) == 400, bare)
  end
  assert(refused("GET / HTTP/1.1\nHost: h\r\n\r\n").why == "a line ends in a bare LF")
  assert(refused("GET / HTTP/1.1\r\nA: b\rc\r\n\r\n").why == "a line holds a bare CR")
end

local function test_a_version_but_1_0_and_1_1_is_505_and_a_malformed_one_400()
  assert(refusal("GET / HTTP/2.0\r\nHost: h\r\n\r\n") == 505)
  assert(refusal("GET / HTTP/0.9\r\n\r\n") == 505)
  assert(refusal("GET / http/1.1\r\nHost: h\r\n\r\n") == 400)
  assert(refusal("GET /\r\n\r\n") == 400)
  assert(refusal("GET  / HTTP/1.1\r\nHost: h\r\n\r\n") == 400)
  local old = assert(read("GET / HTTP/1.0\r\n\r\n"))
  assert(old.close)
end

local function test_host_must_be_named_once_in_1_1()
  assert(refusal("GET / HTTP/1.1\r\n\r\n") == 400)
  assert(refusal("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n") == 400)
  assert(refusal("GET / HTTP/1.0\r\nHost: a\r\nHost: a\r\n\r\n") == 400)
end

local function test_malformed_header_lines_are_400()
  for _, bad in ipairs({
      "Host: h\r\nX: a\rb\r\n",
      "Host: h\r\nX: a\r\n folded\r\n",
      "Host: h\r\nX : a\r\n",
      "Host: h\r\n: a\r\n",
      "Host: h\r\nno colon\r\n",
      "Host: h\r\nX: a\0b\r\n",
      "Host: h\r\nX: a\1b\r\n",
  }) do
    assert(refusal("GET / HTTP/1.1\r\n" .. bad .. "\r\n") == 400, bad)
  end
  local tab = assert(read("GET / HTTP/1.1\r\nHost: h\r\nX:\ta\tb\t\r\n\r\n"))
  assert(tab.headers["x"] == "a\tb")
end

--- A head past head_bytes is 431, counted with the blank lines before it.
local function test_a_head_past_its_limit_is_431()
  local limits: wire.Limits = { head_bytes = 64, body_bytes = 100, line_bytes = 64, max_headers = 100 }
  local request = "GET / HTTP/1.1\r\nHost: h\r\n\r\n"
  assert(read(request, limits) ~= nil)
  assert(refusal(string.rep("\r\n", 20) .. request, limits) == 431)
  assert(refusal("GET / HTTP/1.1\r\nHost: h\r\nX: " .. string.rep("a", 40) .. "\r\n\r\n", limits) == 431)
  assert(refusal("GET /" .. string.rep("a", 100), limits) == 431)
end

--- The refusals that keep one request from being read as two.
local function test_ambiguous_framing_is_refused()
  local head = "POST / HTTP/1.1\r\nHost: h\r\n"
  assert(refusal(head .. "Content-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n") == 400)
  assert(refusal(head .. "Content-Length: 3\r\nContent-Length: 4\r\n\r\n") == 400)
  assert(refusal(head .. "Content-Length: 3, 4\r\n\r\n") == 400)
  assert(refusal(head .. "Content-Length: +3\r\n\r\n") == 400)
  assert(refusal(head .. "Content-Length: 0x3\r\n\r\n") == 400)
  assert(refusal(head .. "Content-Length:\r\n\r\n") == 400)
  assert(refusal(head .. "Transfer-Encoding: gzip\r\n\r\n") == 400)
  assert(refusal(head .. "Transfer-Encoding: chunked, chunked\r\n\r\n") == 400)
  assert(refusal(head .. "Transfer-Encoding: gzip, chunked\r\n\r\n") == 501)
  assert(refusal("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n") == 400)
  assert(refusal(head .. "Transfer-Encoding: chunked\r\nTransfer-Encoding:\r\n\r\n") == 400)
  assert(refusal(head .. "Transfer-Encoding:  \r\nTransfer-Encoding: chunked\r\n\r\n") == 400)
  for _, listed in ipairs({ "chunked, ", "chunked,,", ", chunked", "gzip, , chunked" }) do
    assert(refusal(head .. "Transfer-Encoding: " .. listed .. "\r\n\r\n") == 400, listed)
  end
  local agreed = assert(read(head .. "Content-Length: 3\r\nContent-Length: 003\r\n\r\n"))
  assert(agreed.length == 3)
  local chunked = assert(read(head .. "Transfer-Encoding: Chunked\r\n\r\n"))
  assert(chunked.chunked and chunked.length == nil)
end

--- An expectation but 100-continue is 417; that one, in any case, is
--- waited on, and HTTP/1.0's is not.
local function test_an_expectation_but_100_continue_is_417()
  assert(refusal("PUT / HTTP/1.1\r\nHost: h\r\nExpect: something\r\n\r\n") == 417)
  assert(refusal("PUT / HTTP/1.1\r\nHost: h\r\nExpect: 100-continue, x\r\n\r\n") == 417)
  assert(assert(read("PUT / HTTP/1.1\r\nHost: h\r\nExpect: 100-Continue\r\n\r\n")).continue)
  local old = assert(read("PUT / HTTP/1.0\r\nExpect: 100-continue\r\n\r\n"))
  assert(not old.continue)
end

local function test_a_declared_body_past_its_limit_is_413()
  local head = "POST / HTTP/1.1\r\nHost: h\r\n"
  assert(refusal(head .. "Content-Length: 101\r\n\r\n") == 413)
  assert(refusal(head .. "Content-Length: 99999999999999999999999999\r\n\r\n") == 413)
  assert(assert(read(head .. "Content-Length: 100\r\n\r\n")).length == 100)
end

--- Where the input ends: before a byte, a clean end; within a head, a
--- failure; neither is refused.
local function test_an_end_is_no_refusal()
  local clean = refused("")
  assert(clean.status == 0 and clean.why == "")
  local cut = refused("GET / HTTP/1.1\r\nHo")
  assert(cut.status == 0 and cut.why ~= "")
end

--- What gives `head`, then fails each read as a wait that ran out does, in words of its own.
local class Stalled is Stream.Reader
  mut head: string

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local head = self.head
    if head == "" then return nil, Failures.timeout("the peer sent nothing in time") end
    self.head = ""
    return head
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A read that timed out is told by its failure's kind, whatever its words: a head it cuts short is refused with 408,
--- and a body keeps the failure, which every later read returns.
local function test_a_timeout_is_told_by_its_kind()
  local cut: Stalled = { head = "GET / HTTP/1.1\r\nHo", skip = nil }
  local head, late = wire.read_head(wire.input(cut), LIMITS)
  assert(head == nil and late.status == 408, "the head was not refused with 408")
  local stalled: Stalled = { head = "PUT / HTTP/1.1\r\nHost: h\r\nContent-Length: 2\r\n\r\na", skip = nil }
  local input = wire.input(stalled)
  local body = wire.body(input, assert(wire.read_head(input, LIMITS)))
  assert(Test.chunk(body) == "a" and body.failure == nil)
  for _ = 1, 2 do
    local got, why = body:read()
    assert(got == nil and why.kind == "timeout" and rawequal(why, body.failure), tostring(why))
  end
  assert(body.state == "failed", body.state)
end

--- The body of `text`, a whole request, read whole: the bytes, and how
--- the body stands after.
local function body_of(text: string, limits?: wire.Limits): string, string
  local input = wire.input(Stream.from_string(text))
  local head = assert(wire.read_head(input, limits or LIMITS))
  local body = wire.body(input, head)
  local got, why = Stream.read_all(body)
  if got == nil and (body.state == "over" or body.state == "bad") then
    -- The failure's code is the status the server sends.
    local status = if body.state == "over" then 413 else 400 end
    assert(why.kind == "library" and why.code == status, why)
  end
  return got or "", body.state
end

local function test_a_chunked_body_is_decoded_and_held_to_its_limits()
  local head = "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n"
  local got, state = body_of(head .. "3;a=b\r\nabc\r\nA\r\n0123456789\r\n0\r\nX-T: 1\r\n\r\n")
  assert(got == "abc0123456789" and state == "done", got)
  local _, over = body_of(head .. "65\r\n" .. string.rep("x", 101) .. "\r\n0\r\n\r\n")
  assert(over == "over", over)
  local _, huge = body_of(head .. "fffffffffffffffffff\r\n")
  assert(huge == "over", huge)
  local _, long_trailers = body_of(head .. "0\r\nX: " .. string.rep("a", 1100) .. "\r\n\r\n")
  assert(long_trailers == "over", long_trailers)
  for _, bad in ipairs({ "z\r\n", "3\r\nabcd\r\n", "3 x\r\nabc\r\n", "3\r\nabc\r\n0\r\nbad trailer\r\n\r\n",
      "3\r\nabc\rx\n" }) do
    local _, why = body_of(head .. bad)
    assert(why == "bad", bad .. ": " .. why)
  end
  local _, cut = body_of(head .. "5\r\nab")
  assert(cut == "failed", cut)
  -- A bare LF ends no line of chunked framing, where a proxy may read
  -- the line on past it.
  for _, bare in ipairs({ "2\nab\r\n0\r\n\r\n", "2\r\nab\n0\r\n\r\n", "0\r\nX: 1\n\r\n",
      "0\r\n\n" }) do
    local _, why = body_of(head .. bare)
    assert(why == "bad", bare .. ": " .. why)
  end
  local zeros: mut {string} = {}
  for _ = 1, 40 do
    zeros[#zeros + 1] = string.rep("0", 40) .. "1\r\nx\r\n"
  end
  local _, padded = body_of(head .. table.concat(zeros) .. "0\r\n\r\n")
  assert(padded == "over", padded)
  local _, long_extension = body_of(head .. "1;" .. string.rep("e", 1000) .. "\r\nx\r\n0\r\n\r\n")
  assert(long_extension == "over", long_extension)
end

--- The framing every chunk has counts against no limit but the body's:
--- many small chunks are taken as one large one is.
local function test_many_small_chunks_pass_as_one_large_one()
  local limits: wire.Limits = { head_bytes = 1024, body_bytes = 50000, line_bytes = 1024, max_headers = 100 }
  local parts: mut {string} = { "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n" }
  for _ = 1, 20000 do
    parts[#parts + 1] = "1\r\nx\r\n"
  end
  parts[#parts + 1] = "0\r\n\r\n"
  local got, state = body_of(table.concat(parts), limits)
  assert(state == "done" and #got == 20000, state)
end

--- What the writer refuses, for which the server sends 500.
local function test_check_refuses_what_cannot_be_sent()
  assert(trouble_of({ date = DATE, status = 200, headers = { ["X-Ok"] = "fine" } }) == "")
  assert(trouble_of({ date = DATE, status = 99 }) ~= "")
  assert(trouble_of({ date = DATE, status = 200, headers = { ["Bad Name"] = "x" } }) ~= "")
  assert(trouble_of({ date = DATE, status = 200, headers = { X = "a\nb" } }) ~= "")
  assert(trouble_of({ date = DATE, status = 200, headers = { X = "a\0b" } }) ~= "")
  for _, owned in ipairs({ "Date", "content-length", "Transfer-Encoding", "CONNECTION" }) do
    assert(trouble_of({ date = DATE, status = 200, headers = { [owned] = "x" } }) ~= "", owned)
  end
  assert(trouble_of({ date = DATE, status = 304, body = "x" }) ~= "")
  assert(trouble_of({ date = DATE, status = 204, body = Stream.from_string("") }) ~= "")
  assert(trouble_of({ date = DATE, status = 204, body = "" }) == "")
  assert(trouble_of({ date = DATE, status = 200, body = "x", length = 2 }) ~= "")
  assert(trouble_of({ date = DATE, status = 200, body = Stream.from_string("x"), length = -1 }) ~= "")
end

--- What a list of header values may and may not be.
local function test_check_takes_lists_of_header_values()
  assert(trouble_of({ date = DATE, status = 200, headers = { ["Set-Cookie"] = { "a=1", "b=2" } } }) == "")
  assert(trouble_of({ date = DATE, status = 200, headers = { ["Set-Cookie"] = {} } }) == "")
  assert(trouble_of({ date = DATE, status = 200, headers = { ["Set-Cookie"] = { "a=1", "b\rc" } } }) ~= "")
  assert(trouble_of({ date = DATE, status = 200, headers = { ["Set-Cookie"] = { "a\0" } } }) ~= "")
  for _, owned in ipairs({ "Date", "content-length", "Transfer-Encoding", "CONNECTION" }) do
    assert(trouble_of({ date = DATE, status = 200, headers = { [owned] = { "x" } } }) ~= "", owned)
  end
end

--- `reply`, checked and sent: the bytes written.
local function sent_bytes(reply: wire.Reply): string
  reply.version, reply.date = "HTTP/1.1", DATE
  local why = trouble_of(reply)
  assert(why == "", why)
  local sink = Stream.collect()
  local _ = wire.send(sink, reply)
  return sink:result()
end

--- A head of 64 KiB or more writes the body once, whole, under its
--- Content-Length: no body byte repeats past it.
local function test_a_head_over_a_chunk_leaves_the_body_whole()
  for _, extra in ipairs({ 65000, 65536, 70000, 200000 }) do
    for _, size in ipairs({ 0, 1, 100000 }) do
      local body = string.rep("B", size)
      local text = sent_bytes({ date = DATE, status = 200, headers = { ["X-Big"] = string.rep("h", extra) },
        body = body })
      local split = assert(text:find("\r\n\r\n", 1, true))
      assert(#text - (split + 3) == size, tostring(extra) .. "/" .. tostring(size))
      assert(text:sub(split + 4) == body)
    end
  end
end

--- A list value is one line per element, in order, under the name as
--- given; an empty list is none.
local function test_a_list_header_is_written_one_line_per_element()
  local text = sent_bytes({ date = DATE, status = 200, headers = { ["Set-Cookie"] = { "a=1; Expires=Wed, 21 Oct 2026", "b=2" },
    ["X-None"] = {}, ["X-A"] = "1" } })
  assert(text:find("Set-Cookie: a=1; Expires=Wed, 21 Oct 2026\r\nSet-Cookie: b=2\r\n", 1, true) ~= nil, text)
  assert(text:find("X-None", 1, true) == nil, text)
  assert(text:find("X-A: 1\r\n", 1, true) ~= nil, text)
end

--- A reply's own Content-Length, under any case of its name, is the
--- body's size as `length` is: held to the body, and written once, as
--- the server frames it. Without a body it is a HEAD's size, sent with
--- no bytes, or a 304's, passed on.
local function test_a_given_content_length_is_held_to_the_body()
  local function framed(out: string): string, integer, string
    local head, rest = out:match("^(.-\r\n)\r\n(.*)$")
    assert(head and rest, "a reply is a head, a blank line and a body")
    local _, count = head:lower():gsub("\r\ncontent%-length:", "")
    return head, count, rest
  end
  local record Framed
    reply: wire.Reply
    length: string
    rest: string
  end
  local cases: {Framed} = {
    { reply = { date = DATE, status = 200, headers = { ["content-length"] = "5" }, body = "hello", method = "GET" },
      length = "5", rest = "hello" },
    { reply = { date = DATE, status = 200, headers = { ["CONTENT-LENGTH"] = "005" }, body = "hello" }, length = "5",
      rest = "hello" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "3" }, body = Stream.from_string("abc") },
      length = "3", rest = "abc" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "3" }, body = Stream.from_string("abc"), length = 3 },
      length = "3", rest = "abc" },
    { reply = { date = DATE, status = 200, body = "hello", length = 5 }, length = "5", rest = "hello" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "1234" }, method = "HEAD" },
      length = "1234", rest = "" },
    { reply = { date = DATE, status = 200, length = 1234, method = "HEAD" }, length = "1234", rest = "" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "0" }, method = "GET" }, length = "0",
      rest = "" },
    { reply = { date = DATE, status = 304, headers = { ["Content-Length"] = "10" }, method = "GET" }, length = "10",
      rest = "" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "10" }, body = "", method = "HEAD" },
      length = "10", rest = "" },
  }
  for i, case in ipairs(cases) do
    local head, count, rest = framed(sent_bytes(case.reply))
    assert(count == 1, tostring(i) .. ": " .. head)
    assert(head:find("\r\nContent%-Length: " .. case.length .. "\r\n") ~= nil, tostring(i) .. ": " .. head)
    assert(head:find("Transfer-Encoding", 1, true) == nil, tostring(i))
    assert(rest == case.rest, tostring(i) .. ": " .. rest)
  end
  local record Refused
    reply: wire.Reply
    says: string
  end
  local refusals: {Refused} = {
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "4" }, body = "hello" },
      says = "is 4, but the body is 5 bytes" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "4" }, body = "hello", method = "HEAD" },
      says = "is 4" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "5" }, method = "GET" },
      says = "no body" },
    { reply = { date = DATE, status = 200, length = 5 }, says = "no body" },
    { reply = { date = DATE, status = 200, length = 5, body = "" }, says = "no body" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "3" }, body = Stream.from_string("abc"), length = 4 },
      says = "header is 3, but the length is 4" },
    { reply = { date = DATE, status = 204, headers = { ["Content-Length"] = "0" } }, says = "status 204" },
    { reply = { date = DATE, status = 101, length = 0 }, says = "status 101" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "5", ["content-length"] = "5" }, body = "hello" },
      says = "headers Content-Length and content-length: Content-Length is given twice" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "5 " }, body = "hello" },
      says = "not digits" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "+5" }, body = "hello" },
      says = "not digits" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "5, 5" }, body = "hello" },
      says = "not digits" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = "" }, method = "HEAD" },
      says = "not digits" },
    { reply = { date = DATE, status = 200, headers = { ["Content-Length"] = string.rep("9", 19) }, method = "HEAD" },
      says = "too large" },
  }
  for i, case in ipairs(refusals) do
    local why = trouble_of(case.reply)
    assert(why:find(case.says, 1, true) ~= nil, tostring(i) .. ": " .. why)
  end
end

--- A head is read in time that grows with its size alone: a value with
--- a run of spaces inside it, which a pattern trimming its ends
--- (`^[ \t]*(.-)[ \t]*$`) takes time growing with the square of to read
--- -- seconds at 64 KiB, past the test's timeout at this size -- and one
--- name repeated through the head.
local function test_a_head_of_spaces_or_repeats_is_read_in_linear_time()
  local limits: wire.Limits = { head_bytes = 1024 * 1024, body_bytes = 100, line_bytes = 1024 * 1024, max_headers = 100000 }
  local inside = "x" .. string.rep(" ", 1000000) .. "y"
  local spaces = assert(read("GET / HTTP/1.1\r\nHost: h\r\nX:  " .. inside .. " \t\r\n\r\n", limits))
  assert(spaces.headers["x"] == inside)
  local repeated = assert(read("GET / HTTP/1.1\r\nHost: h\r\n" .. string.rep("X: ab\r\n", 9000) ..
      "\r\n", limits))
  local joined = assert(repeated.headers["x"], "expected a joined X header")
  assert(#joined == 9000 * 4 - 2)
end

--- A body that gives its pieces in order, whatever it is asked for.
local class Giving is Stream.Reader
  pieces: mut {string}

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local piece = table.remove(self.pieces, 1)
    if piece == nil then return false end
    return piece
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A Reader body breaking its contract -- an empty chunk, which would
--- end a chunked reply early, or more than asked, which would run past
--- the Content-Length -- cuts the reply short instead.
local function test_a_reader_breaking_its_contract_cuts_the_reply_short()
  local record Case
    length?: integer
    pieces: {string}
  end
  local cases: {Case} = { { pieces = { "ab", "", "HTTP/1.1 200 OK\r\n\r\n" } },
    { length = 2, pieces = { "abHTTP/1.1 200 OK\r\n\r\n" } } }
  for _, case in ipairs(cases) do
    local pieces: mut {string} = {}
    for i, piece in ipairs(case.pieces) do
      pieces[i] = piece
    end
    local body: Giving = { pieces = pieces, skip = nil }
    local sink = Stream.collect()
    local sent = wire.send(sink, { status = 200, body = body, length = case.length, method = "GET",
      version = "HTTP/1.1", date = DATE })
    assert(sent.close and sent.body_failure ~= "", tostring(case.length))
    assert(not sink:result():find("200 OK\r\n\r\n$"), sink:result())
  end
end

--- A parser of HTTP/1.1 requests, held to small limits.
local function request_parser(): wire.Parser
  return wire.parser({ accepted = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }, head_bytes = 256,
    line_bytes = 64, max_headers = 4, body_bytes = 16, head_only = false, kind = "request" })
end

--- The code a request parser refuses `text` with, failing where it does
--- not.
local function parser_code(text: string): integer
  local p = request_parser()
  local pos = 1
  while true do
    local event = p:feed(text, pos)
    if event.step == "refused" then return event.code end
    assert(event.step ~= "done" and event.step ~= "more", "taken: " .. text)
    pos = event.next
  end
end

--- A body limit below 0 raises, rather than refuse every body.
local function test_a_negative_body_limit_raises()
  local p = request_parser()
  local event = p:feed("POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\n\r\n", 1)
  assert(event.step == "head", event.step)
  Test.raises(function() local _ = p:limit_body(-1) end, "must be from 0")
  assert(p:limit_body(5) == nil)
end

local function test_a_parser_steps_to_the_head_then_the_body_in_pieces_of_at_most_most()
  local text = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\n\r\nhelloGET"
  local p = request_parser()
  local event = p:feed(text, 1)
  assert(event.step == "head" and text:sub(event.next, event.next) == "h", event.step)
  local head = assert(p:message())
  assert(head.first == "POST" and head.second == "/a" and head.protocol == "HTTP/1.1")
  assert(head.length == 5 and head.bodied and not head.chunked and head.headers["host"] == "h")
  local pieces: mut {string} = {}
  local pos = event.next
  while true do
    event = p:feed(text, pos, 2)
    pos = event.next
    if event.step ~= "data" then break end
    local piece = assert(event.piece)
    assert(#piece <= 2, piece)
    pieces[#pieces + 1] = piece
  end
  assert(event.step == "done" and table.concat(pieces) == "hello", event.step)
  assert(text:sub(event.next) == "GET" and p:taken() == #text - 3)
  -- A final step is given again.
  assert(p:feed("more", 1).step == "done")
end

local function test_a_chunked_body_steps_across_any_split()
  local text = "PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nT: v\r\n\r\n"
  for size = 1, 7 do
    local p = request_parser()
    local body: mut {string} = {}
    local last: wire.Step = "more"
    for at = 1, #text, size do
      local chunk = text:sub(at, at + size - 1)
      local pos = 1
      while true do
        local event = p:feed(chunk, pos)
        last, pos = event.step, event.next
        if last == "data" then body[#body + 1] = assert(event.piece) end
        if last ~= "data" and last ~= "head" then break end
      end
    end
    assert(last == "done" and table.concat(body) == "abcde", last)
  end
end

--- The body steps of `body`, given whole after a chunked head: each piece, then the last step or why it was refused.
local function chunked_steps(body: string, g: wire.Grammar, most?: integer): string
  local p = wire.parser(g)
  assert(p:feed("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 1).step == "head")
  local before = p:taken()
  local out: mut {string} = {}
  local pos = 1
  while true do
    local event = p:feed(body, pos, most)
    pos = event.next
    if event.step ~= "data" then
      out[#out + 1] = if event.step == "refused" then event.reason else event.step end
      if event.step == "done" then assert(p:taken() - before == #body and pos == #body + 1) end
      return table.concat(out, "|")
    end
    out[#out + 1] = assert(event.piece)
  end
end

--- Plain chunks given together are one piece, up to `most` and to the body's limit; every other chunk is read, or
--- refused, on its own after them.
local function test_plain_chunks_given_together_are_one_piece()
  local g: wire.Grammar = { accepted = { ["HTTP/1.1"] = true }, head_bytes = 400, line_bytes = 60, max_headers = 4,
    body_bytes = 40, head_only = false, kind = "request" }
  local last = "0\r\n\r\n"
  local ab = "2\r\nab\r\n"
  assert(chunked_steps(ab .. "3\r\ncde\r\n" .. last, g) == "abcde|done")
  assert(chunked_steps("A\r\n0123456789\r\nb\r\n0123456789a\r\n" .. last, g) == "01234567890123456789a|done")
  assert(chunked_steps("1a\r\n" .. ("z"):rep(26) .. "\r\n" .. last, g) == ("z"):rep(26) .. "|done")
  assert(chunked_steps(ab .. "02\r\ncd\r\n" .. ab .. last, g) == "ab|cd|ab|done")
  assert(chunked_steps(ab .. "2;x=y\r\ncd\r\n" .. ab .. last, g) == "ab|cd|ab|done")
  assert(chunked_steps(ab .. ab .. "2\r\nc", g) == "abab|c|more")
  assert(chunked_steps(ab .. ab .. last, g, 3) == "ab|ab|done")
  assert(chunked_steps(ab .. ab .. last, g, 1) == "a|b|a|b|done")
  assert(chunked_steps(ab .. "2\r\ncdX\r\n", g) == "ab|cd|a chunk's data is not followed by CRLF")
  assert(chunked_steps(ab .. "2\ncd\r\n", g) == "ab|a line ends in a bare LF")
  assert(chunked_steps(ab .. "g\r\ncd\r\n", g) == "ab|a chunk's size is not hex")
  local over = "|the body is longer than 40 bytes"
  assert(chunked_steps(ab:rep(21), g) == ("ab"):rep(20) .. over)
  assert(chunked_steps(ab .. "10000002\r\ncd\r\n", g) == "ab" .. over)
  assert(chunked_steps(ab .. "fffffff\r\ncd\r\n", g) == "ab" .. over)
end

--- The answer to a chunked body does not depend on what the core joins: given whole, or cut anywhere, it is the one
--- of the same bytes given one at a time, which it never joins.
local function test_joined_chunks_answer_as_single_bytes_do()
  local g: wire.Grammar = { accepted = { ["HTTP/1.1"] = true }, head_bytes = 90, line_bytes = 60, max_headers = 4,
    body_bytes = 200, head_only = false, kind = "request" }
  local function answer(body: string, size: integer, most?: integer): string
    local p = wire.parser(g)
    assert(p:feed("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 1).step == "head")
    if #body % 2 == 0 then assert(p:limit_body(60) == nil) end
    local data: mut {string} = {}
    for at = 1, #body, size do
      local text = body:sub(at, at + size - 1)
      local pos = 1
      while true do
        local event = p:feed(text, pos, most)
        if event.step == "more" then break end
        if event.step ~= "data" then
          -- What a refused message took is not the same for each cut.
          local taken = if event.step == "done" then p:taken() else 0 end
          return table.concat({ table.concat(data), event.step, tostring(event.code), event.reason, tostring(taken) }, "|")
        end
        data[#data + 1] = assert(event.piece)
        pos = event.next
      end
    end
    return table.concat(data) .. "|more|" .. tostring(p:taken())
  end
  -- A generator of its own, so that a failure is met again.
  local state = 20261223
  local function draw(n: integer): integer
    state = ((state * 48271) % 2147483647)
    return (state % n) + 1
  end
  local forms = { "%x", "%x", "%x", "%X", "0%x", "%x;a=b" }
  local bits = { "\r", "\n", "\r\n", "0", "f", "g", ";", " ", "" }
  for _ = 1, 1500 do
    local parts: mut {string} = {}
    for _ = 1, draw(6) do
      local size = draw(30)
      parts[#parts + 1] = assert(forms[draw(#forms)]):format(size) .. "\r\n" .. ("d"):rep(size) .. "\r\n"
    end
    local body = table.concat(parts) .. "0\r\n\r\n"
    if draw(3) > 1 then
      local at = draw(#body)
      body = body:sub(1, at - 1) .. assert(bits[draw(#bits)]) .. body:sub(at + draw(3) - 1)
    end
    local single = answer(body, 1)
    local most: integer? = if draw(3) == 1 then draw(40) else nil end
    for _, size in ipairs({ #body, draw(#body) }) do
      local got = answer(body, size, most)
      assert(got == single, ("%q in pieces of %d: %s, not %s"):format(body, size, got, single))
    end
  end
end

local function test_a_parser_refuses_with_the_status_a_server_sends()
  assert(parser_code("GET / HTTP/1.1\r\nX: " .. ("a"):rep(80) .. "\r\n\r\n") == 431)
  assert(parser_code("GET / HTTP/1.1\r\nA: 1\r\nB: 1\r\nC: 1\r\nD: 1\r\nE: 1\r\n\r\n") == 431)
  assert(parser_code("POST / HTTP/1.1\r\nContent-Length: 17\r\n\r\n") == 413)
  assert(parser_code("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n11\r\n") == 413)
  assert(parser_code("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n") == 501)
  assert(parser_code("POST / HTTP/1.1\r\nTransfer-Encoding: chunked, chunked\r\n\r\n") == 400)
  assert(parser_code("POST / HTTP/1.1\r\nTransfer-Encoding: chunked, gzip\r\n\r\n") == 400)
  assert(parser_code("GET / HTTP/2.0\r\n\r\n") == 505)
  assert(parser_code("GET / RTSP/1.0\r\n\r\n") == 400)
  assert(parser_code("GET /#f HTTP/1.1\r\n\r\n") == 400)
end

--- A chunk's data followed by anything but CRLF is refused, so that
--- the bytes past a chunk's size are never read as the next chunk's
--- size line (request smuggling): whole, and split at every byte.
local function test_a_chunk_not_followed_by_crlf_is_refused()
  local head = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
  local crlf <const> = "a chunk's data is not followed by CRLF"
  local reasons: {string:string} = { ["3\r\nabcd\r\n0\r\n\r\n"] = crlf, ["3\r\nabc0\r\n\r\n"] = crlf,
    ["3\r\nabc\r0\r\n\r\n"] = crlf, ["3\r\nabcX\r\n"] = crlf,
    ["3\r\nabc\n0\r\n\r\n"] = "a line ends in a bare LF" }
  for tail, reason in pairs(reasons) do
    local text = head .. tail
    for size = 1, #text do
      local p = request_parser()
      local event: wire.Event = { step = "more", next = 1, code = 0, reason = "" }
      for at = 1, #text, size do
        local chunk = text:sub(at, at + size - 1)
        local pos = 1
        repeat
          event = p:feed(chunk, pos)
          pos = event.next
        until event.step ~= "data" and event.step ~= "head"
        if event.step == "refused" then break end
      end
      assert(event.step == "refused" and event.code == 400, tail .. ": " .. event.step)
      assert(event.reason == reason, tail .. ": " .. event.reason)
    end
  end
end

local function test_a_parser_finishes_empty_only_before_a_message()
  local p = request_parser()
  assert(p:feed("\r\n\r\n", 1).step == "more" and p:finish().step == "empty")
  local q = request_parser()
  assert(q:feed("GET / HT", 1).step == "more")
  local event = q:finish()
  assert(event.step == "refused" and event.code == 400, event.step)
end

--- A line past line_bytes, or a header past max_headers, is 431; a
--- chunked body's size line or trailer past line_bytes fails the body
--- as over its limit.
local function test_a_line_or_a_count_of_headers_past_its_limit_is_431()
  local limits: wire.Limits = { head_bytes = 1024, body_bytes = 100, line_bytes = 32, max_headers = 3 }
  assert(read("GET / HTTP/1.1\r\nHost: h\r\nX: " .. string.rep("a", 27) .. "\r\n\r\n", limits) ~= nil)
  assert(refusal("GET / HTTP/1.1\r\nHost: h\r\nX: " .. string.rep("a", 28) .. "\r\n\r\n", limits) == 431)
  assert(refusal("GET /" .. string.rep("a", 40) .. " HTTP/1.1\r\nHost: h\r\n\r\n", limits) == 431)
  assert(read("GET / HTTP/1.1\r\nHost: h\r\nA: 1\r\nB: 2\r\n\r\n", limits) ~= nil)
  assert(refusal("GET / HTTP/1.1\r\nHost: h\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n", limits) == 431)
  local chunked = "PUT / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n"
  local _, long_size = body_of(chunked .. "1;" .. string.rep("x", 40) .. "\r\na\r\n0\r\n\r\n", limits)
  assert(long_size == "over", long_size)
  local _, long_trailer = body_of(chunked .. "0\r\nT: " .. string.rep("v", 40) .. "\r\n\r\n", limits)
  assert(long_trailer == "over", long_trailer)
end

--- What reading `text` answers: its headers, in name order, or the status and reason of the refusal. A head given whole
--- has its plain lines read in the core, and one given a byte at a time has none.
local function headers_of(text: string, bytewise: boolean): string
  local p = request_parser()
  local step = if bytewise then 1 else #text end
  for at = 1, #text, step do
    local event = p:feed(text:sub(at, at + step - 1), 1)
    if event.step == "refused" then return ("%d %s"):format(event.code, event.reason) end
    if event.step == "head" then
      local out: mut {string} = {}
      for name, value in pairs(assert(p:message()).headers) do
        out[#out + 1] = ("%q=%q"):format(name, value)
      end
      table.sort(out)
      return table.concat(out, " ")
    end
  end
  return "more"
end

--- Each byte in a name, at either end of a value, inside one and in the line's end reads the same in the core as in Teal.
local function test_each_byte_of_a_header_line_reads_the_same_in_the_core()
  for byte = 0, 255 do
    local c = string.char(byte)
    for _, line in ipairs({ "x" .. c .. ": v\r\n", c .. "x: v\r\n", "x" .. c .. "v\r\n", "x:" .. c .. "v\r\n",
        "x: v" .. c .. "w\r\n", "x: v" .. c .. "\r\n", "x: v" .. c .. "\n", "x: v\r" .. c }) do
      local text = "GET / HTTP/1.1\r\nHost: h\r\n" .. line .. "\r\n"
      local whole, single = headers_of(text, false), headers_of(text, true)
      assert(whole == single, ("%q: %s in the core, %s in Teal"):format(line, whole, single))
    end
  end
end

--- The core takes each plain line itself, a name of 256 bytes among them, and stops at the first that is not plain.
local function test_the_core_takes_plain_header_lines()
  local lines = "A: 1\r\nb-C:\t2 3 \r\n"
  local headers: mut {string:string} = {}
  local at, taken, bytes = raw_fields.read("x" .. lines .. "\r\n", 2, 100, 100, 100, headers)
  assert(at == #lines + 2 and taken == 2 and bytes == #lines, ("%d %d %d"):format(at, taken, bytes))
  assert(headers["a"] == "1" and headers["b-c"] == "2 3", headers["b-c"])
  for size = 255, 257 do
    local name = ("n"):rep(size)
    local text = name .. ": v\r\n"
    local _, count = raw_fields.read(text, 1, 1000, 1000, 100, {})
    assert(count == (if size <= 256 then 1 else 0 end), tostring(size))
    -- Teal reads the name the core leaves.
    assert(assert(read("GET / HTTP/1.1\r\nHost: h\r\n" .. text .. "\r\n")).headers[name] == "v", tostring(size))
  end
end

--- A CRLF split across two reads ends a line; an LF alone, split from
--- the line before it, is refused all the same.
local function test_a_line_end_split_across_reads_is_held_to_crlf()
  local p = request_parser()
  assert(p:feed("GET / HTTP/1.1\r", 1).step == "more")
  assert(p:feed("\nHost: h\r\n\r\n", 1).step == "head")
  local q = request_parser()
  assert(q:feed("GET / HTTP/1.1", 1).step == "more")
  local event = q:feed("\nHost: h\r\n\r\n", 1)
  assert(event.step == "refused" and event.reason == "a line ends in a bare LF", event.reason)
  assert(refusal("GET / HTTP/1.1\r\nHost: h\n\r\n") == 400)
end

-- A string body that does not fit in one slice with its head goes out
-- through `span` after the head alone, a slice at a time, as the same bytes a plain write
-- sends, at every size around a slice; a span that fails ends the
-- reply, which closes, and no span follows it.
local function test_a_large_string_body_goes_out_in_spans_of_itself()
  local chunk = 64 * 1024
  local bare = Stream.collect()
  local _ = wire.send(bare, { status = 200, body = "", date = DATE, version = "HTTP/1.1" })
  -- The head of a body's reply: "0" in its Content-Length is one digit.
  local head = #bare:result() - 1
  local first = chunk - head
  -- A body near a slice names a 5-digit length, 4 bytes past "0"'s.
  for _, size in ipairs({ first - 5, first - 4, first - 3, first, chunk, chunk + 1, first + chunk - 4, first + chunk - 3, 200000 }) do
    local body = string.rep("0123456789", size // 10 + 1):sub(1, size)
    local plain = Stream.collect()
    local _ = wire.send(plain, { status = 200, body = body, date = DATE, version = "HTTP/1.1" })
    local spanned = Stream.collect()
    local spans: mut {integer} = {}
    local _ = wire.send(spanned, { status = 200, body = body, date = DATE, version = "HTTP/1.1" },
      function(data: string, from: integer, to: integer): (true) | (nil, Failure)
        assert(from >= 1 and to <= #data and to - from + 1 <= chunk, ("%d %d"):format(from, to))
        spans[#spans + 1] = to - from + 1
        return spanned:write(data:sub(from, to))
      end)
    assert(spanned:result() == plain:result(), tostring(size))
    -- A body that fits in one slice with its head goes with it; a
    -- larger one goes after the head alone, in spans.
    local with_head = chunk - (#plain:result() - size)
    local want = if size <= with_head then 0 else (size + chunk - 1) // chunk end
    assert(#spans == want, ("%d: %d spans, not %d"):format(size, #spans, want))
  end
  local body = string.rep("x", 300000)
  local calls = 0
  local sent = wire.send(Stream.collect(), { status = 200, body = body, date = DATE, version = "HTTP/1.1" },
    function(_data: string, _from: integer, _to: integer): (true) | (nil, Failure)
      calls = calls + 1
      return nil, Failures.new("the peer left")
    end)
  assert(calls == 1 and sent.close and sent.write_failure == "the peer left", sent.write_failure)
end

-- A reply with many header names, or a list of many values, has every
-- line written, in name order and in the form [`wire.write_lines`] gives.
local function test_a_reply_with_many_headers_writes_them_all()
  local many: mut {string: string | {string}} = {}
  for i = 1, 70 do
    many[("X-%03d"):format(i)] = tostring(i)
  end
  local values: mut {string} = {}
  for i = 1, 300 do
    values[i] = ("c%d=v"):format(i)
  end
  for _, headers in ipairs({ many, { ["Set-Cookie"] = values, ["Content-Length"] = "2" } }) do
    local reply: wire.Reply = { status = 200, headers = headers, body = "hi", date = "Thu, 01 Jan 1970 00:00:00 GMT" }
    assert(wire.check(reply))
    local sink = Stream.collect()
    local _ = wire.send(sink, reply)
    local lines: mut {string} = { "HTTP/1.1 200 OK", "Date: Thu, 01 Jan 1970 00:00:00 GMT" }
    wire.write_lines(lines, wire.lines(headers, "content-length"))
    lines[#lines + 1] = "Content-Length: 2"
    local want = table.concat(lines, "\r\n") .. "\r\n\r\nhi"
    assert(sink:result() == want, sink:result())
  end
end

--- One input's heads, read one after another by a parser it keeps, are what a fresh input reads of each: nothing of a
--- head (its headers, a repeated one, its size, its body's) shows in the next.
local function test_each_head_of_one_input_is_read_as_the_first_is()
  local heads: {string} = {
    "GET /a HTTP/1.1\r\nHost: one\r\nCookie: a=1\r\nCookie: b=2\r\nX-Long: " .. ("v"):rep(700) .. "\r\n\r\n",
    "GET /b?q HTTP/1.1\r\nHost: two\r\nCookie: c=3\r\n\r\n",
    "PUT /c HTTP/1.1\r\nHost: three\r\nContent-Length: 3\r\n\r\n",
    "\r\nHEAD /d HTTP/1.1\r\nHost: four\r\nX-Long: " .. ("w"):rep(700) .. "\r\n\r\n",
    "PUT /e HTTP/1.1\r\nHost: five\r\nTransfer-Encoding: chunked\r\n\r\n",
    "POST /f HTTP/1.1\r\nHost: six\r\nContent-Length: 0\r\n\r\n",
    "GET /g HTTP/1.0\r\n\r\n",
  }
  local bodies: {string:string} = { ["/c"] = "abc", ["/e"] = "2\r\nhi\r\n0\r\n\r\n" }
  local function said(head: wire.Head): string
    local names: mut {string} = {}
    for name, value in pairs(head.headers) do
      names[#names + 1] = name .. "=" .. value
    end
    table.sort(names)
    return table.concat({ head.method, head.target, head.version, tostring(head.length), tostring(head.chunked),
      tostring(head.close), tostring(head.parser:taken()), table.concat(names, ";") }, " ")
  end
  local all: mut {string} = {}
  for _, text in ipairs(heads) do
    all[#all + 1] = text
    all[#all + 1] = bodies[text:match("(/%l)") or ""] or ""
  end
  local input = wire.input(Stream.from_string(table.concat(all)))
  for i, text in ipairs(heads) do
    local head = assert(wire.read_head(input, LIMITS), "head " .. tostring(i))
    local alone = assert(read(text))
    assert(said(head) == said(alone), said(head) .. "\n" .. said(alone))
    local body = wire.body(input, head)
    local bodied = bodies[head.path] ~= nil
    -- One request's own limit on its body is not the next one's.
    if not bodied then assert(head.parser:limit_body(0) == nil) end
    -- A parser that reads a body is not the next head's: a task may hold the body's Reader still.
    assert((input.spare ~= nil) == (not bodied), head.path)
    assert(body:drain(), head.path)
  end
  local over, ended = wire.read_head(input, LIMITS)
  assert(over == nil and ended.status == 0)
end

--- A Host already found to be one is not looked at again; another is, however many came before it.
local function test_each_other_host_of_one_input_is_held_to_what_a_host_is()
  local input = wire.input(Stream.from_string("GET / HTTP/1.1\r\nHost: ok\r\n\r\nGET / HTTP/1.1\r\nHost: ok\r\n\r\n" ..
      "GET / HTTP/1.1\r\nHost: a,b\r\n\r\n"))
  assert(wire.read_head(input, LIMITS))
  assert(wire.read_head(input, LIMITS))
  local head, ended = wire.read_head(input, LIMITS)
  assert(head == nil and ended.status == 400 and ended.why == "the Host is no host and port", ended!.why)
end
