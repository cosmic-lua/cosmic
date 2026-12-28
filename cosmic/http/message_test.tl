--- cosmic.http.message case by case: what a reader takes, what it
--- refuses and why, that where the feeds split decides nothing, and
--- what the formatters write.

local Bench = require("cosmic.bench")
local Message = require("cosmic.http.message")

--- Reads `text` as one request: fed whole, then the stream ended.
local function request(text: string, opts?: Message.Options): Message.RequestRead
  local reader = Message.request_reader(opts)
  local read = reader:feed(text)
  if read.status == "more" then read = reader:finish() end
  return read
end

--- Reads `text` as one response: fed whole, then the stream ended.
local function response(text: string, opts?: Message.Options): Message.ResponseRead
  local reader = Message.response_reader(opts)
  local read = reader:feed(text)
  if read.status == "more" then read = reader:finish() end
  return read
end

--- A header map as text, names in order.
local function listed(headers: {string:string}): string
  local names: mut {string} = {}
  for name in pairs(headers) do
    names[#names + 1] = name
  end
  table.sort(names)
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    out[#out + 1] = name .. "=" .. (headers[name] or "")
  end
  return table.concat(out, "|")
end

--- What a request read says, as text, `next` left out: it is a
--- position in the last feed, so it differs with the split.
local function request_text(read: Message.RequestRead): string
  local got = read.request
  if got == nil then return read.status .. " " .. read.reason end
  return table.concat({ read.status, tostring(read.consumed), got.method, got.target, got.protocol,
    listed(got.headers), got.body }, "\n")
end

--- [`request_text`] for a response.
local function response_text(read: Message.ResponseRead): string
  local got = read.response
  if got == nil then return read.status .. " " .. read.reason end
  return table.concat({ read.status, tostring(read.consumed), got.protocol, tostring(got.status), got.reason,
    listed(got.headers), got.body }, "\n")
end

--- `text` read as a request, fed in pieces of `size` bytes.
local function request_in_pieces(text: string, size: integer, opts?: Message.Options): Message.RequestRead
  local reader = Message.request_reader(opts)
  for at = 1, #text, size do
    local read = reader:feed(text:sub(at, at + size - 1))
    if read.status ~= "more" then return read end
  end
  return reader:finish()
end

--- `text` read as a response, fed in pieces of `size` bytes.
local function response_in_pieces(text: string, size: integer, opts?: Message.Options): Message.ResponseRead
  local reader = Message.response_reader(opts)
  for at = 1, #text, size do
    local read = reader:feed(text:sub(at, at + size - 1))
    if read.status ~= "more" then return read end
  end
  return reader:finish()
end

--- Why `text` is refused as a request, whole and a byte at a time;
--- fails where it is taken or the two differ.
local function refusal(text: string, opts?: Message.Options): string
  local whole = request(text, opts)
  assert(whole.status == "refused", "not refused: " .. text)
  local bytewise = request_in_pieces(text, 1, opts)
  assert(bytewise.status == "refused" and bytewise.reason == whole.reason,
    ("%q: whole %q, a byte at a time %q"):format(text, whole.reason, bytewise.reason))
  assert(whole.request == nil and whole.consumed == 0 and whole.next == 1)
  return whole.reason
end

--- [`refusal`] of a response.
local function response_refusal(text: string, opts?: Message.Options): string
  local whole = response(text, opts)
  assert(whole.status == "refused", "not refused: " .. text)
  local bytewise = response_in_pieces(text, 1, opts)
  assert(bytewise.status == "refused" and bytewise.reason == whole.reason,
    ("%q: whole %q, a byte at a time %q"):format(text, whole.reason, bytewise.reason))
  return whole.reason
end

local function test_a_request_with_a_content_length_is_read_with_its_body()
  local text = "POST /a?b HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nX-A:  1 \r\nx-a: 2\r\n\r\nhelloNEXT"
  local read = request(text)
  local got = assert(read.request, read.reason)
  assert(read.status == "done" and read.reason == "")
  assert(got.method == "POST" and got.target == "/a?b" and got.protocol == "HTTP/1.1")
  assert(got.body == "hello", got.body)
  assert(got.headers["host"] == "h" and got.headers["x-a"] == "1, 2", got.headers["x-a"])
  local values = assert(got.values["x-a"])
  assert(#values == 2 and values[1] == "1" and values[2] == "2")
  assert(text:sub(read.next) == "NEXT" and read.consumed == #text - 4, tostring(read.consumed))
end

local function test_a_request_with_no_length_has_no_body()
  local text = "GET / HTTP/1.1\r\nHost: h\r\n\r\nGET /2 HTTP/1.1\r\n\r\n"
  local read = request(text)
  local got = assert(read.request, read.reason)
  assert(got.body == "" and text:sub(read.next) == "GET /2 HTTP/1.1\r\n\r\n", tostring(read.next))
  -- A reader holds no rule above the message: no Host is taken.
  local second = assert(Message.request_reader():feed(text, read.next).request)
  assert(second.target == "/2" and next(second.headers) == nil)
end

local function test_repeated_headers_are_joined_and_kept_apart()
  local read = response("HTTP/1.1 200 OK\r\nSet-Cookie: a=1\r\nContent-Length: 0\r\nset-cookie: b=2\r\n\r\n")
  local got = assert(read.response, read.reason)
  assert(got.headers["set-cookie"] == "a=1, b=2", got.headers["set-cookie"])
  local cookies = assert(got.values["set-cookie"])
  assert(#cookies == 2 and cookies[1] == "a=1" and cookies[2] == "b=2")
  local asked = assert(request("GET / HTTP/1.1\r\nCookie: a=1\r\nCookie: b=2\r\n\r\n").request)
  assert(asked.headers["cookie"] == "a=1; b=2", asked.headers["cookie"])
end

local function test_a_chunked_body_is_decoded_and_its_trailers_dropped()
  local text = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" ..
    "5;ext=1\r\nhello\r\n006\r\n world\r\n0\r\nX-Trailer: t\r\n\r\nrest"
  local read = request(text)
  local got = assert(read.request, read.reason)
  assert(got.body == "hello world", got.body)
  assert(got.headers["x-trailer"] == nil and text:sub(read.next) == "rest")
  assert(read.consumed == #text - 4)
  local answered = assert(response("HTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n1\r\na\r\n0\r\n\r\n").response)
  assert(answered.body == "a")
end

local function test_a_response_with_no_length_runs_to_the_end_of_the_stream()
  local reader = Message.response_reader()
  assert(reader:feed("HTTP/1.0 200 OK\r\nServer: s\r\n\r\nall of").status == "more")
  assert(reader:feed(" it").status == "more")
  local read = reader:finish()
  local got = assert(read.response, read.reason)
  assert(got.body == "all of it" and got.protocol == "HTTP/1.0" and read.consumed == 39, tostring(read.consumed))
  assert(read.next == 1)
end

--- RTSP names no body by naming no length (RFC 2326 12.14, RFC 7826
--- 18.17): such a response ends at its head, where an HTTP one would
--- wait for the stream's end.
local function test_a_response_of_rtsp_with_no_length_has_no_body()
  local rtsp: Message.Options = { protocol = "RTSP/1.0" }
  local text = "RTSP/1.0 200 OK\r\nCSeq: 3\r\n\r\nRTSP/1.0 200 OK\r\nCSeq: 4\r\nContent-Length: 2\r\n\r\nok"
  local read = Message.response_reader(rtsp):feed(text)
  local got = assert(read.response, read.reason)
  assert(read.status == "done" and got.body == "" and got.headers["cseq"] == "3")
  assert(read.consumed == 28 and read.next == 29, tostring(read.next))
  local second = assert(Message.response_reader(rtsp):feed(text, read.next).response)
  assert(second.headers["cseq"] == "4" and second.body == "ok")
  assert(response_text(response_in_pieces(text, 1, rtsp)) == response_text(read))
  -- HTTP's own rule is kept where HTTP is read.
  local http = Message.response_reader({ protocols = { "RTSP/1.0", "HTTP/1.1" } })
  assert(http:feed("HTTP/1.1 200 OK\r\n\r\nall").status == "more")
  assert(assert(http:finish().response).body == "all")
end

--- `lengthless` frames a response that names no length as it is told,
--- whatever its protocol: AirPlay's HTTP responses have no body there.
local function test_lengthless_frames_a_response_that_names_no_length()
  local empty: Message.Options = { lengthless = "empty" }
  local text = "HTTP/1.1 200 OK\r\n\r\nHTTP/1.1 470 Connection Authorization Required\r\n\r\n"
  local read = Message.response_reader(empty):feed(text)
  assert(read.status == "done" and assert(read.response, read.reason).body == "" and read.next == 20,
    tostring(read.next))
  local second = assert(Message.response_reader(empty):feed(text, read.next).response)
  assert(second.status == 470 and second.body == "")
  assert(response_text(response_in_pieces(text, 1, empty)) == response_text(read))
  -- A length is still read, and a request is not framed by it.
  assert(assert(response("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", empty).response).body == "ok")
  local post = assert(request("POST / HTTP/1.1\r\nContent-Length: 1\r\n\r\nx", empty).request)
  assert(post.body == "x")
  -- "to close" runs any protocol's response to the stream's end.
  local closing = Message.response_reader({ protocol = "RTSP/1.0", lengthless = "to close" })
  assert(closing:feed("RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\nrest").status == "more")
  assert(assert(closing:finish().response).body == "rest")
  -- A reader of either kind takes it too.
  local either = Message.reader({ lengthless = "empty" }):feed("HTTP/1.1 200 OK\r\n\r\nGET / HTTP/1.1\r\n\r\n")
  assert(either.kind == "response" and either.next == 20)
end

local function test_a_response_that_takes_no_body_ends_at_its_head()
  for _, status in ipairs({ "100", "101", "204", "304" }) do
    local text = "HTTP/1.1 " .. status .. " X\r\nContent-Length: 5\r\n\r\nNEXT!"
    local read = response(text)
    local got = assert(read.response, read.reason)
    assert(got.body == "" and text:sub(read.next) == "NEXT!", status)
  end
  local head = response("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nNEXT!", { head_only = true })
  assert(assert(head.response).body == "" and head.next == 39)
  local chunked = response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nNEXT!", { head_only = true })
  assert(assert(chunked.response).body == "" and chunked.next == 48)
  -- The framing a bodiless response names is still held to the grammar.
  assert(response_refusal("HTTP/1.1 204 No Content\r\nContent-Length: x\r\n\r\n") == "Content-Length is not digits")
end

local function test_a_status_line_is_read_with_or_without_a_reason()
  local with = assert(response("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").response)
  assert(with.status == 404 and with.reason == "Not Found")
  local without = assert(response("HTTP/1.1 200\r\nContent-Length: 0\r\n\r\n").response)
  assert(without.status == 200 and without.reason == "")
  local blank = assert(response("HTTP/1.1 200 \r\nContent-Length: 0\r\n\r\n").response)
  assert(blank.reason == "")
  assert(response_refusal("HTTP/1.1 200OK\r\n\r\n") == "the status line is not protocol, status and reason")
  assert(response_refusal("HTTP/1.1 20 OK\r\n\r\n") == "the status line is not protocol, status and reason")
  assert(response_refusal("HTTP/1.1 2000 OK\r\n\r\n") == "the status line is not protocol, status and reason")
  assert(response_refusal("HTTP/1.1 099 Low\r\n\r\n") == "the status is below 100")
  assert(response_refusal("HTTP/1.1 200 a\0b\r\n\r\n") == "the reason phrase holds a control byte")
  assert(response_refusal("GET / HTTP/1.1\r\n\r\n") == "the status line is not protocol, status and reason")
end

local function test_rtsp_is_read_where_it_is_asked_for()
  local rtsp: Message.Options = { protocol = "RTSP/1.0" }
  local asked = request("DESCRIBE rtsp://cam.test/stream RTSP/1.0\r\nCSeq: 2\r\nAccept: application/sdp\r\n\r\n", rtsp)
  local got = assert(asked.request, asked.reason)
  assert(got.method == "DESCRIBE" and got.target == "rtsp://cam.test/stream" and got.protocol == "RTSP/1.0")
  assert(got.headers["cseq"] == "2" and got.body == "")
  local sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\n"
  local answered = response("RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Type: application/sdp\r\nContent-Length: " ..
      tostring(#sdp) .. "\r\n\r\n" .. sdp, rtsp)
  local reply = assert(answered.response, answered.reason)
  assert(reply.protocol == "RTSP/1.0" and reply.status == 200 and reply.body == sdp)
  local star = assert(request("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n", rtsp).request)
  assert(star.target == "*")
end

local function test_a_protocol_not_asked_for_is_refused()
  assert(refusal("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n") == "the protocol is not HTTP/1.0 or HTTP/1.1")
  assert(refusal("GET / HTTP/2.0\r\n\r\n") == "the protocol is not HTTP/1.0 or HTTP/1.1")
  assert(refusal("GET / http/1.1\r\n\r\n") == "the protocol is not HTTP/1.0 or HTTP/1.1")
  local rtsp: Message.Options = { protocol = "RTSP/1.0" }
  assert(refusal("GET / HTTP/1.1\r\n\r\n", rtsp) == "the protocol is not RTSP/1.0")
  assert(refusal("OPTIONS * RTSP/2.0\r\n\r\n", rtsp) == "the protocol is not RTSP/1.0")
  assert(response_refusal("HTTP/1.1 200 OK\r\n\r\n", rtsp) == "the protocol is not RTSP/1.0")
  assert(assert(request("GET / HTTP/1.0\r\n\r\n").request).protocol == "HTTP/1.0")
  assert(refusal("GET / HTTP/1.1\r\n\r\n", { protocol = "HTTP/1.0" }) == "the protocol is not HTTP/1.0")
end

--- One connection may carry HTTP and RTSP: a reader of both reads each
--- message by the protocol it names.
local function test_a_reader_of_several_protocols_reads_each()
  local both: Message.Options = { protocols = { "RTSP/1.0", "HTTP/1.1" } }
  local info = assert(request("GET /info HTTP/1.1\r\n\r\n", both).request)
  assert(info.protocol == "HTTP/1.1")
  assert(assert(request("GET /info HTTP/1.0\r\n\r\n", both).request).protocol == "HTTP/1.0")
  local setup = assert(request("SETUP rtsp://h.test/1 RTSP/1.0\r\nCSeq: 1\r\n\r\n", both).request)
  assert(setup.protocol == "RTSP/1.0" and setup.method == "SETUP")
  assert(refusal("GET / HTTP/2.0\r\n\r\n", both) == "the protocol is not HTTP/1.0 or HTTP/1.1 or RTSP/1.0")
  assert(refusal("GET / HTTP/1.0\r\n\r\n", { protocols = { "RTSP/1.0" } }) == "the protocol is not RTSP/1.0")
  -- Chunks go with HTTP/1.1 alone, whatever else the reader takes.
  assert(refusal("POST / RTSP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", both) ==
      "a message that is not HTTP/1.1 holds Transfer-Encoding")
end

local function test_a_malformed_first_line_is_refused()
  local why = "the request line is not method, target and protocol"
  assert(refusal("GET /\r\n\r\n") == why)
  assert(refusal("GET  / HTTP/1.1\r\n\r\n") == why)
  assert(refusal("GET / HTTP/1.1 \r\n\r\n") == why)
  assert(refusal(" GET / HTTP/1.1\r\n\r\n") == why)
  assert(refusal("GET /a b HTTP/1.1\r\n\r\n") == why)
  assert(refusal("G(T / HTTP/1.1\r\n\r\n") == "the method is not a token")
  assert(refusal("GET /\1 HTTP/1.1\r\n\r\n") == "the target holds a byte outside visible ASCII, or a '#'")
  assert(refusal("GET /\xc3\xa9 HTTP/1.1\r\n\r\n") == "the target holds a byte outside visible ASCII, or a '#'")
  assert(refusal("GET /\t HTTP/1.1\r\n\r\n") == "the target holds a byte outside visible ASCII, or a '#'")
  -- A fragment is never sent: a target holding one is refused, as the
  -- server refuses it.
  assert(refusal("GET /a#b HTTP/1.1\r\n\r\n") == "the target holds a byte outside visible ASCII, or a '#'")
end

local function test_a_line_end_that_is_not_crlf_is_refused()
  assert(refusal("GET / HTTP/1.1\nHost: h\r\n\r\n") == "a line ends in a bare LF")
  assert(refusal("GET / HTTP/1.1\r\nHost: h\n\r\n") == "a line ends in a bare LF")
  assert(refusal("GET / HTTP/1.1\r\nHost: h\r\n\n") == "a line ends in a bare LF")
  assert(refusal("\nGET / HTTP/1.1\r\n\r\n") == "a line ends in a bare LF")
  assert(refusal("GET / HTTP/1.1\r\nA: b\rc\r\n\r\n") == "a line holds a bare CR")
  assert(refusal("GET / HTTP/1.1\r\r\n\r\n") == "a line holds a bare CR")
  assert(refusal("GET / HTTP/1.1\r\nA: b\r\r\n\r\n") == "a line holds a bare CR")
end

local function test_blank_lines_before_the_first_line_are_passed_over()
  local read = request("\r\n\r\nGET / HTTP/1.1\r\n\r\n")
  assert(assert(read.request).method == "GET" and read.consumed == 22)
end

local function test_a_malformed_header_line_is_refused()
  assert(refusal("GET / HTTP/1.1\r\n folded: x\r\n\r\n") == "a header line is folded (obs-fold)")
  assert(refusal("GET / HTTP/1.1\r\nA: b\r\n\tmore\r\n\r\n") == "a header line is folded (obs-fold)")
  assert(refusal("GET / HTTP/1.1\r\nno colon\r\n\r\n") == "a header line holds no ':'")
  assert(refusal("GET / HTTP/1.1\r\nA : b\r\n\r\n") == "a header's name is not a token (space before ':'?)")
  assert(refusal("GET / HTTP/1.1\r\n: b\r\n\r\n") == "a header's name is not a token (space before ':'?)")
  assert(refusal("GET / HTTP/1.1\r\nA: b\0c\r\n\r\n") == "header A holds a control byte")
  assert(refusal("GET / HTTP/1.1\r\nA: b\127\r\n\r\n") == "header A holds a control byte")
  assert(assert(request("GET / HTTP/1.1\r\nA: b\tc\r\n\r\n").request).headers["a"] == "b\tc")
end

--- The shapes that let two readers disagree on where a message ends.
local function test_request_smuggling_shapes_are_refused()
  local both = "a message holds both Content-Length and Transfer-Encoding"
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n") == both)
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n0\r\n\r\n") == both)
  assert(response_refusal("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n") == both)
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\nabcde") == "Content-Length's values differ")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 4, 5\r\n\r\nabcde") == "Content-Length's values differ")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: +4\r\n\r\nabcd") == "Content-Length is not digits")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 4 4\r\n\r\nabcd") == "Content-Length is not digits")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 0x4\r\n\r\nabcd") == "Content-Length is not digits")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n") == "Content-Length is not digits")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length:\r\n\r\n") == "Content-Length is empty")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length : 4\r\n\r\nabcd") == "a header's name is not a token (space before ':'?)")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 4\r\n Transfer-Encoding: chunked\r\n\r\n") ==
      "a header line is folded (obs-fold)")
  local coding = "the transfer coding is not chunked alone"
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n") == coding)
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n") == coding)
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n") == coding)
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: xchunked\r\n\r\n0\r\n\r\n") == coding)
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: identity\r\n\r\n") == coding)
  -- An empty coding is refused, not dropped, as the server refuses it.
  local empty = "a Transfer-Encoding names an empty coding"
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding:\r\n\r\n") == empty)
  for _, value in ipairs({ "chunked,", "chunked, ", ", chunked", "chunked,,chunked", "chunked, \t,", " \t" }) do
    assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: " .. value .. "\r\n\r\n0\r\n\r\n") == empty, value)
  end
  assert(refusal("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding:\r\n\r\n0\r\n\r\n") == empty)
  assert(response_refusal("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked,\r\n\r\n0\r\n\r\n") == empty)
  assert(response_refusal("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n") == coding)
  local version = "a message that is not HTTP/1.1 holds Transfer-Encoding"
  assert(refusal("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n") == version)
  assert(refusal("SETUP * RTSP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", { protocol = "RTSP/1.0" }) == version)
  -- Values that agree are one length (RFC 9112 6.3).
  assert(assert(request("POST / HTTP/1.1\r\nContent-Length: 4\r\nContent-Length: 04\r\n\r\nabcd").request).body == "abcd")
end

local function test_malformed_chunked_framing_is_refused()
  local head = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
  assert(refusal(head .. "x\r\n") == "a chunk's size is not hex")
  assert(refusal(head .. "\r\n") == "a chunk's size is not hex")
  assert(refusal(head .. "-1\r\n") == "a chunk's size is not hex")
  assert(refusal(head .. "0x5\r\nhello\r\n0\r\n\r\n") == "a chunk's extension is malformed")
  assert(refusal(head .. "5 5\r\nhello\r\n0\r\n\r\n") == "a chunk's extension is malformed")
  assert(refusal(head .. "5\nhello\r\n0\r\n\r\n") == "a line ends in a bare LF")
  assert(refusal(head .. "5\r\nhello\n0\r\n\r\n") == "a line ends in a bare LF")
  assert(refusal(head .. "5\r\nhelloX\r\n0\r\n\r\n") == "a chunk's data is not followed by CRLF")
  assert(refusal(head .. "5\r\nhello!\n0\r\n\r\n") == "a line ends in a bare LF")
  assert(refusal(head .. "5\r\nhello\r\r\n") == "a chunk's data is not followed by CRLF")
  assert(refusal(head .. "0\r\nbad trailer\r\n\r\n") == "a trailer is malformed: a header line holds no ':'")
  assert(refusal(head .. "0\r\n folded: t\r\n\r\n") == "a trailer is malformed: a header line is folded (obs-fold)")
  assert(refusal(head .. "ffffffffffffffff\r\n") == "the body is longer than 1048576 bytes")
  assert(refusal(head .. "5\r\nhel") == "the stream ended within a message")
  assert(refusal(head .. "5\r\nhello\r\n0\r\n") == "the stream ended within a message")
end

local function test_each_limit_is_held()
  local small: Message.Options = { head_bytes = 64, line_bytes = 32, max_headers = 2, body_bytes = 8 }
  assert(assert(request("GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\n\r\n", small).request).headers["b"] == "2")
  assert(refusal("GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n", small) == "more than 2 headers")
  assert(refusal("GET /" .. ("a"):rep(40) .. " HTTP/1.1\r\n\r\n", small) == "a line is longer than 32 bytes")
  assert(refusal("GET / HTTP/1.1\r\nA: " .. ("a"):rep(40), small) == "a line is longer than 32 bytes")
  -- A line of exactly line_bytes, its CRLF counted, is taken.
  assert(request("GET /" .. ("a"):rep(16) .. " HTTP/1.1\r\n\r\n", small).status == "done")
  assert(refusal("GET /" .. ("a"):rep(17) .. " HTTP/1.1\r\n\r\n", small) == "a line is longer than 32 bytes")
  local long = "GET / HTTP/1.1\r\nA: " .. ("a"):rep(20) .. "\r\nB: " .. ("b"):rep(17) .. "\r\n\r\n"
  assert(#long == 65 and refusal(long, small) == "the head is longer than 64 bytes")
  local fits = "GET / HTTP/1.1\r\nA: " .. ("a"):rep(20) .. "\r\nB: " .. ("b"):rep(16) .. "\r\n\r\n"
  assert(#fits == 64 and request(fits, small).status == "done")
  assert(refusal(("\r\n"):rep(40), small) == "the head is longer than 64 bytes")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 9\r\n\r\n", small) == "the body is longer than 8 bytes")
  assert(refusal("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n", { body_bytes = 8 }) ==
      "the body is longer than 8 bytes")
  assert(assert(request("POST / HTTP/1.1\r\nContent-Length: 8\r\n\r\n12345678", small).request).body == "12345678")
  local chunked = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
  local roomy: Message.Options = { head_bytes = 64, body_bytes = 8 }
  assert(refusal(chunked .. "5\r\nhello\r\n4\r\n", roomy) == "the body is longer than 8 bytes")
  assert(refusal(chunked .. "9\r\n", roomy) == "the body is longer than 8 bytes")
  assert(assert(request(chunked .. "5\r\nhello\r\n3\r\n wo\r\n0\r\n\r\n", roomy).request).body == "hello wo")
  -- Extensions, zeros before a size and trailers count against the head.
  local spent = "a chunked body's extensions and trailers exceed 64 bytes"
  assert(refusal(chunked .. "1;" .. ("e"):rep(20) .. "\r\na\r\n", roomy) == spent)
  assert(refusal(chunked .. ("0"):rep(20) .. "1\r\na\r\n", roomy) == spent)
  assert(refusal(chunked .. "0\r\nT: " .. ("t"):rep(20) .. "\r\n\r\n", roomy) == spent)
  assert(response_refusal("HTTP/1.1 200 OK\r\n\r\n123456789", roomy) == "the body is longer than 8 bytes")
  assert(assert(response("HTTP/1.1 200 OK\r\n\r\n12345678", roomy).response).body == "12345678")
end

local function test_the_stream_ending_is_empty_before_a_message_and_a_refusal_within_one()
  assert(Message.request_reader():finish().status == "empty")
  assert(Message.response_reader():finish().status == "empty")
  assert(request("\r\n\r\n").status == "empty")
  for _, cut in ipairs({ "G", "GET / HTTP/1.1\r", "GET / HTTP/1.1\r\n", "GET / HTTP/1.1\r\nA: b\r\n",
      "POST / HTTP/1.1\r\nContent-Length: 3\r\n\r\nab" }) do
    assert(refusal(cut) == "the stream ended within a message", cut)
  end
  assert(response_refusal("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nab") == "the stream ended within a message")
end

local function test_an_answer_but_more_is_final()
  local reader = Message.request_reader()
  local done = reader:feed("GET / HTTP/1.1\r\n\r\nrest")
  assert(done.status == "done" and done.next == 19)
  assert(reader:feed("GET /other HTTP/1.1\r\n\r\n") == done and reader:finish() == done)
  local refuser = Message.response_reader()
  local refused = refuser:feed("nonsense\r\n")
  assert(refused.status == "refused")
  assert(refuser:feed("HTTP/1.1 200 OK\r\n\r\n") == refused and refuser:finish() == refused)
  local ended = Message.request_reader()
  local empty = ended:finish()
  assert(ended:feed("GET / HTTP/1.1\r\n\r\n") == empty and empty.status == "empty")
end

--- Messages of every framing, each cut in two at every byte and fed a
--- byte at a time.
local function test_where_the_feeds_split_decides_nothing()
  local requests = {
    "GET / HTTP/1.1\r\nHost: h\r\n\r\n",
    "\r\nPOST /p HTTP/1.1\r\nContent-Length: 11\r\nA: 1\r\na: 2\r\n\r\nhello world",
    "PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;x=y\r\nhello\r\n1\r\n!\r\n0\r\nT: t\r\n\r\n",
    "GET / HTTP/1.1\r\nA: b\rc\r\n\r\n",
    "POST / HTTP/1.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n",
    "PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX\r\n0\r\n\r\n",
    "GET / HTTP/1.1\r\nA: " .. ("a"):rep(80) .. "\r\n\r\n",
  }
  local opts: Message.Options = { line_bytes = 64 }
  for _, text in ipairs(requests) do
    local whole = request_text(request(text, opts))
    for cut = 1, #text - 1 do
      local reader = Message.request_reader(opts)
      local read = reader:feed(text:sub(1, cut))
      if read.status == "more" then read = reader:feed(text:sub(cut + 1)) end
      if read.status == "more" then read = reader:finish() end
      assert(request_text(read) == whole, ("cut at %d of %q: %s"):format(cut, text, request_text(read)))
    end
    assert(request_text(request_in_pieces(text, 1, opts)) == whole, text)
    assert(request_text(request_in_pieces(text, 3, opts)) == whole, text)
  end
  local responses = {
    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    "HTTP/1.1 200 OK\r\n\r\nto the end",
    "HTTP/1.1 204 No Content\r\n\r\n",
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n",
    "HTTP/1.1 200\tOK\r\n\r\n",
  }
  for _, text in ipairs(responses) do
    local whole = response_text(response(text))
    for cut = 1, #text - 1 do
      local reader = Message.response_reader()
      local read = reader:feed(text:sub(1, cut))
      if read.status == "more" then read = reader:feed(text:sub(cut + 1)) end
      if read.status == "more" then read = reader:finish() end
      assert(response_text(read) == whole, ("cut at %d of %q: %s"):format(cut, text, response_text(read)))
    end
    assert(response_text(response_in_pieces(text, 1)) == whole, text)
  end
end

--- Three requests in one feed are read one after another, each reader
--- fed the chunk from where the one before stopped.
local function test_pipelined_messages_are_read_one_reader_each()
  local bytes = "GET /1 HTTP/1.1\r\n\r\n" ..
    "POST /2 HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc" ..
    "POST /3 HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\ndef\r\n0\r\n\r\n"
  local seen: mut {string} = {}
  local consumed = 0
  local at = 1
  while at <= #bytes do
    local read = Message.request_reader():feed(bytes, at)
    local got = assert(read.request, read.reason)
    seen[#seen + 1] = got.target .. "=" .. got.body
    consumed = consumed + read.consumed
    at = read.next
  end
  assert(table.concat(seen, " ") == "/1= /2=abc /3=def", table.concat(seen, " "))
  assert(consumed == #bytes)
  -- A feed that ends exactly at a message's end leaves nothing.
  local exact = Message.request_reader():feed("GET /1 HTTP/1.1\r\n\r\n")
  assert(exact.status == "done" and exact.next == 20 and exact.consumed == 19)
end

--- A body sent a byte at a time costs its length: a megabyte fed so
--- would not end under a reader that copied what it held at each feed.
local function test_a_large_body_fed_in_small_pieces_is_read()
  local body = ("0123456789abcdef"):rep(4096)
  local text = "POST / HTTP/1.1\r\nContent-Length: " .. tostring(#body) .. "\r\n\r\n" .. body
  local read = request_in_pieces(text, 7)
  assert(assert(read.request, read.reason).body == body)
end

--- A feed of many lines costs its length: a reader that copied the rest
--- of the feed at each line would spend the square of it, and not end
--- within a test's time.
local function test_a_feed_of_many_lines_is_read_in_time_linear_in_it()
  local chunks: mut {string} = { "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" }
  for _ = 1, 200000 do
    chunks[#chunks + 1] = "1\r\na\r\n"
  end
  chunks[#chunks + 1] = "0\r\n\r\n"
  local read = request(table.concat(chunks))
  assert(#assert(read.request, read.reason).body == 200000)
  local blank = request(("\r\n"):rep(500000) .. "GET / HTTP/1.1\r\n\r\n", { head_bytes = 2 * 1024 * 1024 })
  assert(blank.status == "done", blank.reason)
end

--- Many small messages in one feed cost its length: a result that
--- copied the bytes after its message would cost the square of it.
local function test_many_pipelined_messages_in_one_feed_are_read_in_time_linear_in_it()
  local bytes = ("GET / HTTP/1.1\r\n\r\n"):rep(100000)
  local count, at = 0, 1
  while at <= #bytes do
    local read = Message.request_reader():feed(bytes, at)
    assert(read.status == "done", read.reason)
    count, at = count + 1, read.next
  end
  assert(count == 100000 and at == #bytes + 1)
end

--- A chunked body's extensions, zeros and trailers may bring the head's
--- count to head_bytes and no further.
local function test_chunked_framing_is_counted_to_the_byte()
  local head = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
  assert(#head == 47)
  -- 4 of extension, 4 of zeros and 6 of trailer: 61 in all.
  local body = "1;abc\r\na\r\n000001\r\nb\r\n0\r\nT: t\r\n\r\n"
  assert(assert(request(head .. body, { head_bytes = 61 }).request).body == "ab")
  assert(refusal(head .. body, { head_bytes = 60 }) == "a chunked body's extensions and trailers exceed 60 bytes")
end

--- A position before the chunk's first byte reads from the first, and
--- one past its last reads nothing: neither counts from the chunk's end,
--- as a negative position given to a string function would.
local function test_a_position_outside_the_chunk_is_held_to_it()
  local bytes = "GET /1 HTTP/1.1\r\n\r\nGET /2 HTTP/1.1\r\n\r\n"
  for _, from in ipairs({ 0, -1, -19, math.mininteger }) do
    local read = Message.request_reader():feed(bytes, from)
    assert(assert(read.request, read.reason).target == "/1" and read.next == 20 and read.consumed == 19, tostring(from))
  end
  for _, from in ipairs({ #bytes + 1, #bytes + 100, math.maxinteger }) do
    local reader = Message.request_reader()
    assert(reader:feed(bytes, from).status == "more" and reader:finish().status == "empty", tostring(from))
  end
end

local function test_options_that_are_not_what_they_say_raise()
  local ok, why = pcall(Message.request_reader, { protocol = "rtsp" })
  assert(not ok and tostring(why):find("is not a name and version", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Message.response_reader, { body_bytes = 0 })
  assert(not ok and tostring(why):find("body_bytes must be positive", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Message.request_reader, { max_headers = -1 })
  assert(not ok and tostring(why):find("max_headers must be positive", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Message.reader, { protocol = "RTSP/1.0", protocols = { "RTSP/1.0" } })
  assert(not ok and tostring(why):find("not both", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Message.response_reader, { protocols = {} })
  assert(not ok and tostring(why):find("protocols is empty", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Message.request_reader, { protocols = { "HTTP/1.1", "rtsp" } })
  assert(not ok and tostring(why):find("is not a name and version", 1, true) ~= nil, tostring(why))
end

--- A reader of either kind tells requests and responses apart by their
--- first line, and frames each as the reader of its kind would.
local function test_a_reader_of_either_kind_reads_requests_and_responses()
  local opts: Message.Options = { protocols = { "RTSP/1.0", "HTTP/1.1" } }
  local bytes = "GET /info HTTP/1.1\r\n\r\n" ..
    "RTSP/1.0 200 OK\r\nCSeq: 3\r\n\r\n" ..
    "POST /event RTSP/1.0\r\nContent-Length: 2\r\n\r\nhi" ..
    "HTTP/1.1 204 No Content\r\n\r\n"
  local seen: mut {string} = {}
  local at = 1
  while at <= #bytes do
    local read = Message.reader(opts):feed(bytes, at)
    assert(read.status == "done", read.reason)
    if read.kind == "request" then
      local got = assert(read.request)
      assert(read.response == nil)
      seen[#seen + 1] = got.method .. " " .. got.protocol .. " " .. got.body
    else
      local got = assert(read.response)
      assert(read.kind == "response" and read.request == nil)
      seen[#seen + 1] = tostring(got.status) .. " " .. got.protocol .. " " .. got.body
    end
    at = read.next
  end
  assert(table.concat(seen, "|") == "GET HTTP/1.1 |200 RTSP/1.0 |POST RTSP/1.0 hi|204 HTTP/1.1 ",
    table.concat(seen, "|"))
  -- An HTTP response that names no length still runs to the stream's end.
  local reader = Message.reader()
  assert(reader:feed("HTTP/1.1 200 OK\r\n\r\nto the").status == "more")
  local ended = reader:finish()
  assert(ended.kind == "response" and assert(ended.response).body == "to the")
  -- head_only holds of a response alone.
  local head = Message.reader({ head_only = true })
  assert(assert(head:feed("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n").response).body == "")
  local post = Message.reader({ head_only = true }):feed("POST / HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc")
  assert(assert(post.request).body == "abc")
  -- A refusal names no kind, and each kind's grammar is held.
  local function either_refusal(text: string): string
    local whole = Message.reader():feed(text)
    assert(whole.status == "refused" and whole.kind == nil and whole.request == nil and whole.response == nil)
    local bytewise = Message.reader()
    local read = bytewise:feed(text:sub(1, 1))
    for i = 2, #text do
      if read.status ~= "more" then break end
      read = bytewise:feed(text:sub(i, i))
    end
    assert(read.reason == whole.reason, read.reason)
    return whole.reason
  end
  assert(either_refusal("nonsense\r\n") == "the request line is not method, target and protocol")
  local neither = "the first line is neither a request line nor a status line"
  assert(either_refusal("HTTP/2 200 OK\r\n") == neither)
  assert(either_refusal(" GET / HTTP/1.1\r\n") == neither)
  assert(either_refusal("G(T / HTTP/1.1\r\n") == neither)
  assert(either_refusal("HTTP/1.1 20 OK\r\n") == "the status line is not protocol, status and reason")
  assert(either_refusal("HTTP/1.1 / HTTP/1.1\r\n") == "the status line is not protocol, status and reason")
  assert(either_refusal("RTSP/1.0 200 OK\r\n") == "the protocol is not HTTP/1.0 or HTTP/1.1")
  assert(Message.reader():finish().status == "empty")
end

--- The bytes [`Message.format_request`] writes of `parts`; fails the
--- test where it refuses them.
local function written_request(parts: Message.RequestParts): string
  local text, why = Message.format_request(parts)
  assert(text ~= nil, tostring(why))
  return text
end

--- The bytes [`Message.format_response`] writes of `parts`; fails the
--- test where it refuses them.
local function written_response(parts: Message.ResponseParts): string
  local text, why = Message.format_response(parts)
  assert(text ~= nil, tostring(why))
  return text
end

local function test_a_request_is_written_from_its_parts()
  local text = assert(Message.format_request({
    method = "POST", target = "/a?b",
    headers = { Host = "h.test", ["X-List"] = { "1", "2" }, Accept = "*/*" }, body = "hello",
  }))
  assert(text == "POST /a?b HTTP/1.1\r\nAccept: */*\r\nHost: h.test\r\nX-List: 1\r\nX-List: 2\r\n" ..
      "Content-Length: 5\r\n\r\nhello", text)
  assert(written_request({ method = "GET", target = "/" }) == "GET / HTTP/1.1\r\n\r\n")
  -- An empty body is written as one, with its length; nil writes none.
  assert(written_request({ method = "POST", target = "/", body = "" }) ==
      "POST / HTTP/1.1\r\nContent-Length: 0\r\n\r\n")
  local given = assert(Message.format_request({ method = "PUT", target = "/", body = "ab",
    headers = { ["content-length"] = "2" } }))
  assert(given == "PUT / HTTP/1.1\r\ncontent-length: 2\r\n\r\nab", given)
  local rtsp = assert(Message.format_request({ method = "PLAY", target = "rtsp://cam.test/stream",
    protocol = "RTSP/1.0", headers = { CSeq = "4", Session = "12345678" } }))
  assert(rtsp == "PLAY rtsp://cam.test/stream RTSP/1.0\r\nCSeq: 4\r\nSession: 12345678\r\n\r\n", rtsp)
end

--- Fields are written in the order given, for a peer that reads one; a
--- Content-Length among them stays where it is put.
local function test_fields_are_written_in_the_order_given()
  local setup = assert(Message.format_request({
    method = "SETUP", target = "rtsp://h.test/1", protocol = "RTSP/1.0", body = "bplx",
    fields = {
      { name = "User-Agent", value = "AirPlay/1" }, { name = "Content-Type", value = "application/x-plist" },
      { name = "Content-Length", value = "4" }, { name = "CSeq", value = "3" },
    },
  }))
  assert(setup == "SETUP rtsp://h.test/1 RTSP/1.0\r\nUser-Agent: AirPlay/1\r\nContent-Type: application/x-plist\r\n" ..
      "Content-Length: 4\r\nCSeq: 3\r\n\r\nbplx", setup)
  -- With no length given, the one written goes last; headers follow
  -- the fields, in name order, and a field's name may repeat.
  local mixed = assert(Message.format_request({ method = "POST", target = "/", body = "ab",
    fields = { { name = "Z", value = "1" }, { name = "A", value = "2" }, { name = "Z", value = "3" } },
    headers = { Y = "4", B = { "5", "6" } } }))
  assert(mixed == "POST / HTTP/1.1\r\nZ: 1\r\nA: 2\r\nZ: 3\r\nB: 5\r\nB: 6\r\nY: 4\r\nContent-Length: 2\r\n\r\nab",
    mixed)
  local reply = assert(Message.format_response({ status = 200, protocol = "RTSP/1.0",
    fields = { { name = "CSeq", value = "3" }, { name = "Audio-Latency", value = "0" } } }))
  assert(reply == "RTSP/1.0 200 OK\r\nCSeq: 3\r\nAudio-Latency: 0\r\n\r\n", reply)
  assert(assert(Message.response_reader({ protocol = "RTSP/1.0" }):feed(reply).response).headers["cseq"] == "3")
  -- What the headers are held to, fields are too, and across both.
  local function why(parts: Message.RequestParts): string
    local text, reason = Message.format_request(parts)
    assert(text == nil, "written: " .. tostring(text))
    return tostring(reason)
  end
  local length: Message.Field = { name = "Content-Length", value = "2" }
  assert(why({ method = "PUT", target = "/", body = "abc", fields = { length } }) ==
      "the Content-Length is 2, but the body is 3 bytes")
  assert(why({ method = "PUT", target = "/", body = "ab", fields = { length, length } }) ==
      "Content-Length is given twice")
  assert(why({ method = "PUT", target = "/", body = "ab", fields = { length },
    headers = { ["content-length"] = "2" } }) == "Content-Length is given twice")
  assert(why({ method = "PUT", target = "/", fields = { { name = "Transfer-Encoding", value = "chunked" } },
    headers = { ["transfer-encoding"] = "chunked" } }) == "Transfer-Encoding is given twice")
  assert(why({ method = "GET", target = "/", fields = { { name = "A B", value = "1" } } })
      :find("its name is not a token", 1, true))
  assert(why({ method = "GET", target = "/", fields = { { name = "A", value = "1\r\nB: 2" } } })
      :find("control byte", 1, true))
end

local function test_a_response_is_written_from_its_parts()
  local text = assert(Message.format_response({ status = 404, headers = { ["Content-Type"] = "text/plain" },
    body = "no\n" }))
  assert(text == "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\nno\n", text)
  assert(written_response({ status = 204 }) == "HTTP/1.1 204 No Content\r\n\r\n")
  assert(written_response({ status = 204, body = "" }) == "HTTP/1.1 204 No Content\r\n\r\n")
  assert(written_response({ status = 200, body = "" }) == "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
  assert(written_response({ status = 299, reason = "Fine" }) == "HTTP/1.1 299 Fine\r\n\r\n")
  assert(written_response({ status = 299 }) == "HTTP/1.1 299 \r\n\r\n")
  local rtsp = assert(Message.format_response({ status = 200, protocol = "RTSP/1.0", headers = { CSeq = "4" } }))
  assert(rtsp == "RTSP/1.0 200 OK\r\nCSeq: 4\r\n\r\n", rtsp)
  -- A HEAD's reply names the size of a body it does not carry.
  local head = assert(Message.format_response({ status = 200, headers = { ["Content-Length"] = "10" } }))
  assert(head == "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n", head)
end

--- A Content-Length is held to the rule its reader holds to: zeros
--- before the digits count toward no size.
local function test_a_content_length_with_leading_zeros_is_written_as_its_reader_reads_it()
  local zeros = ("0"):rep(18) .. "3"
  local text = assert(Message.format_request({ method = "PUT", target = "/", body = "abc",
    headers = { ["Content-Length"] = zeros } }))
  assert(text:find("\r\nContent%-Length: " .. zeros .. "\r\n\r\nabc$") ~= nil, text)
  local read = Message.request_reader():feed(text)
  assert(read.status == "done" and assert(read.request).body == "abc", read.status)
end

--- What a formatter refuses, with a fragment of why.
local function test_parts_a_reader_would_refuse_are_not_written()
  local function request_why(parts: Message.RequestParts): string
    local text, why = Message.format_request(parts)
    assert(text == nil, "written: " .. tostring(text))
    return tostring(why)
  end
  local function response_why(parts: Message.ResponseParts): string
    local text, why = Message.format_response(parts)
    assert(text == nil, "written: " .. tostring(text))
    return tostring(why)
  end
  assert(request_why({ method = "G T", target = "/" }) == "the method is not an HTTP token")
  assert(request_why({ method = "", target = "/" }) == "the method is not an HTTP token")
  assert(request_why({ method = "GET", target = "/a b" }) == "the target holds a byte outside visible ASCII, or a '#'")
  assert(request_why({ method = "GET", target = "/#f" }) == "the target holds a byte outside visible ASCII, or a '#'")
  assert(request_why({ method = "GET", target = "" }) == "the target holds a byte outside visible ASCII, or a '#'")
  assert(request_why({ method = "GET", target = "/\r\nX: y" }) == "the target holds a byte outside visible ASCII, or a '#'")
  assert(request_why({ method = "GET", target = "/", protocol = "HTTP/1.1\r\nX: y" }):find("name and version", 1, true))
  assert(request_why({ method = "GET", target = "/", headers = { ["A B"] = "1" } }):find("its name is not a token", 1, true))
  assert(request_why({ method = "GET", target = "/", headers = { A = "1\r\nB: 2" } }):find("control byte", 1, true))
  assert(request_why({ method = "GET", target = "/", headers = { A = { "ok", "1\n2" } } }):find("control byte", 1, true))
  assert(request_why({ method = "PUT", target = "/", body = "abc", headers = { ["Content-Length"] = "2" } }) ==
      "the Content-Length is 2, but the body is 3 bytes")
  assert(request_why({ method = "PUT", target = "/", headers = { ["Content-Length"] = "x" } }) ==
      "Content-Length is not one value of at most 18 digits")
  assert(request_why({ method = "PUT", target = "/", headers = { ["Content-Length"] = { "1", "1" } } }) ==
      "Content-Length is not one value of at most 18 digits")
  assert(request_why({ method = "PUT", target = "/",
    headers = { ["Content-Length"] = "1", ["content-length"] = "1" } }) == "Content-Length is given twice")
  assert(request_why({ method = "PUT", target = "/", headers = { ["Content-Length"] = ("9"):rep(19) } }) ==
      "Content-Length is not one value of at most 18 digits")
  local coded = "Transfer-Encoding"
  assert(request_why({ method = "PUT", target = "/", headers = { [coded] = "chunked", ["Content-Length"] = "0" } }) ==
      "Content-Length and Transfer-Encoding are both given")
  assert(response_why({ status = 200, headers = { [coded] = "chunked", ["content-length"] = "0" } }) ==
      "Content-Length and Transfer-Encoding are both given")
  assert(request_why({ method = "PUT", target = "/", headers = { [coded] = "gzip" } }) ==
      "the Transfer-Encoding is not chunked alone")
  assert(request_why({ method = "PUT", target = "/", headers = { [coded] = { "chunked", "chunked" } } }) ==
      "the Transfer-Encoding is not chunked alone")
  assert(request_why({ method = "PUT", target = "/",
    headers = { [coded] = "chunked", ["transfer-encoding"] = "chunked" } }) == "Transfer-Encoding is given twice")
  assert(request_why({ method = "PUT", target = "/", protocol = "HTTP/1.0", headers = { [coded] = "chunked" } }) ==
      "Transfer-Encoding goes with HTTP/1.1 alone")
  assert(response_why({ status = 200, protocol = "RTSP/1.0", headers = { [coded] = "chunked" } }) ==
      "Transfer-Encoding goes with HTTP/1.1 alone")
  assert(request_why({ method = "PUT", target = "/", body = "a", headers = { ["Transfer-Encoding"] = "chunked" } })
      :find("Transfer-Encoding", 1, true))
  assert(response_why({ status = 99 }) == "the status is not from 100 to 999")
  assert(response_why({ status = 1000 }) == "the status is not from 100 to 999")
  assert(response_why({ status = 200, reason = "a\r\nb" }) == "the reason phrase holds a control byte")
  assert(response_why({ status = 204, body = "x" }) == "no body goes with the status")
  assert(response_why({ status = 200, protocol = "rtsp/1.0" }):find("name and version", 1, true))
end

--- A status that takes no body is written the same with none and with
--- an empty one, a length the headers give kept (a 304 names a 200's).
local function test_a_bodiless_status_takes_an_empty_body_as_none()
  local headers: {string: string | {string}} = { ["Content-Length"] = "5" }
  local none = assert(Message.format_response({ status = 304, headers = headers }))
  assert(none == "HTTP/1.1 304 Not Modified\r\nContent-Length: 5\r\n\r\n", none)
  assert(written_response({ status = 304, headers = headers, body = "" }) == none)
end

--- A request with a Transfer-Encoding header and no body is the head of
--- a body the caller chunks itself.
local function test_a_head_for_a_body_the_caller_chunks_is_written()
  local head = assert(Message.format_request({ method = "POST", target = "/",
    headers = { ["Transfer-Encoding"] = "chunked" } }))
  local read = request(head .. "3\r\nabc\r\n0\r\n\r\n")
  assert(assert(read.request, read.reason).body == "abc")
  local cased = assert(Message.format_response({ status = 200, headers = { ["transfer-encoding"] = "Chunked" } }))
  assert(cased == "HTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n", cased)
end

--- `text` fed to a step reader `size` bytes a chunk, then the stream
--- ended: each step but `more`, a piece as its bytes, the head as its
--- status, and the final step's status and reason.
local function stepped(text: string, size: integer, opts?: Message.Options): string
  local reader = Message.response_steps(opts)
  local out: mut {string} = {}
  local function took(step: Message.Step): boolean
    local head = step.response
    local line = ""
    if step.status == "head" and head ~= nil then
      line = "head " .. tostring(head.status) .. " " .. head.reason .. " " .. head.body
    elseif step.status == "data" then
      line = "data " .. tostring(step.piece)
    elseif step.status ~= "more" then
      line = step.status .. (if step.reason ~= "" then " " .. step.reason else "" end)
    end
    if line ~= "" then out[#out + 1] = line end
    return step.status ~= "more" and step.status ~= "head" and step.status ~= "data"
  end
  for at = 1, #text, size do
    local chunk = text:sub(at, at + size - 1)
    local from = 1
    while true do
      local step = reader:feed(chunk, from)
      if took(step) then return table.concat(out, "|") end
      if step.status == "more" then break end
      from = step.next
    end
  end
  local _ = took(reader:finish())
  return table.concat(out, "|")
end

--- A step reader gives the head as soon as it is read and a chunked body
--- a piece at a time as the bytes bring it, wherever the feeds split.
local function test_a_step_reader_gives_the_head_then_the_body_as_it_comes()
  local chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n2\r\nef\r\n0\r\n\r\n"
  assert(stepped(chunked, #chunked) == "head 200 OK |data abcdef|done", stepped(chunked, #chunked))
  local split = stepped(chunked, 3)
  local body = split:match("^head 200 OK |(.*)|done$")!
  local pieces = body:gsub("data ", ""):gsub("|", "")
  assert(pieces == "abcdef", split)
  -- No length: the body runs to the end of the stream, as a response reader's does.
  local plain = "HTTP/1.1 200 OK\r\n\r\nhello"
  assert(stepped(plain, 100) == "head 200 OK |data hello|done", stepped(plain, 100))
  -- The body is not bounded unless asked: one past the bound is refused.
  local long = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef"
  assert(stepped(long, 100) == "head 200 OK |data abcdef|done", stepped(long, 100))
  -- Past a response reader's 1 MiB, a stream goes on.
  local size = 2 * 1024 * 1024
  local huge = Message.response_steps()
  local head = huge:feed("HTTP/1.1 200 OK\r\nContent-Length: " .. tostring(size) .. "\r\n\r\n")
  assert(head.status == "head", head.status)
  local piece = ("x"):rep(64 * 1024)
  local taken = 0
  local last: Message.Step = huge:feed(piece)
  while last.status == "data" do
    taken = taken + #(last.piece or "")
    last = huge:feed(piece, last.next)
    if last.status == "more" and taken < size then last = huge:feed(piece) end
  end
  assert(last.status == "done" and taken == size, last.status .. " " .. tostring(taken))
  local over = stepped(long, 100, { body_bytes = 4 })
  assert(over == "refused the body is longer than 4 bytes", over)
  -- What a response reader refuses, a step reader refuses.
  local bad = stepped("HTTP/1.1 200 OK\nX: y\r\n\r\n", 100)
  assert(bad == "refused a line ends in a bare LF", bad)
  assert(stepped("", 10) == "empty", stepped("", 10))
end

--- A request of a few headers written.
local function bench_format_a_request(b: Bench.B)
  local headers: {string:string} = { Host = "example.com", Accept = "*/*", ["User-Agent"] = "cosmic", ["X-Id"] = "123" }
  for _ = 1, b.n do
    assert(Message.format_request({ method = "GET", target = "/a", headers = headers }))
  end
end

--- A response written with a body of 64 KiB.
local function bench_format_a_response_of_64_kib(b: Bench.B)
  local headers: {string:string} = { ["Content-Type"] = "text/plain", ["Cache-Control"] = "no-store" }
  local body = ("x"):rep(64 * 1024)
  for _ = 1, b.n do
    assert(Message.format_response({ status = 200, headers = headers, body = body }))
  end
end

--- A request as a browser sends it read, given whole: 14 headers, a long cookie among them.
local function bench_read_a_request_of_a_browser(b: Bench.B)
  local text = table.concat({ "GET /inbox?page=2 HTTP/1.1", "Host: mail.example.com", "Connection: keep-alive",
    "sec-ch-ua: \"Chromium\";v=\"130\", \"Not?A_Brand\";v=\"99\"", "sec-ch-ua-mobile: ?0",
    "sec-ch-ua-platform: \"macOS\"", "Upgrade-Insecure-Requests: 1",
    "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36",
    "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8",
    "Sec-Fetch-Site: same-origin", "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document",
    "Accept-Encoding: gzip, deflate, br, zstd", "Accept-Language: en-US,en;q=0.9",
    "Cookie: session=" .. ("0123456789abcdef"):rep(32), "", "" }, "\r\n")
  for _ = 1, b.n do
    local read = Message.request_reader():feed(text)
    assert(read.request ~= nil, read.reason)
  end
end

--- A response of 64 KiB in chunks of `size` bytes read, given whole.
local function read_chunks(b: Bench.B, size: integer)
  local chunk = ("%x\r\n"):format(size) .. ("x"):rep(size) .. "\r\n"
  local text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" .. chunk:rep((64 * 1024) // size) .. "0\r\n\r\n"
  for _ = 1, b.n do
    local read = Message.response_reader():feed(text)
    assert(read.response ~= nil and #assert(read.response).body == 64 * 1024, read.reason)
  end
end

local function bench_read_64_chunks_of_1_kib(b: Bench.B) read_chunks(b, 1024) end

local function bench_read_4_chunks_of_16_kib(b: Bench.B) read_chunks(b, 16 * 1024) end
