--- A request whose connection is reset, as after a machine was saved and goes on: it is sent again, or its body goes on.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local BODY <const> = ("0123456789"):rep(1000)

--- What a test does with a server's address and a way to count its requests.
local type Use = function(url: string, seen: {string})

--- Runs `use` beside a server that reads one byte of each request, so that its close is a reset, and sends the next of
--- `replies`. It closes the connection once `told` returns true, by the number of the request.
local function resetting(replies: {string}, told: function(i: integer): boolean, use: Use)
  local seen: mut {string} = {}
  Poll.within(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serving = Poll.spawn(function()
      while true do
        local conn, _ = listener:accept()
        if conn == nil then return end
        local i = #seen + 1
        local reply = replies[i] or ""
        -- A whole reply is to a request that is read.
        local asked = conn:read(if reply:find("whole", 1, true) ~= nil then 65536 else 1 end)!
        seen[#seen + 1] = if asked == false then "" else asked end
        assert(conn:write(reply))
        while not told(i) do
          assert(Clock.sleep(Clock.ms(1)))
        end
        assert(conn:close())
      end
    end)
    use("http://127.0.0.1:" .. tostring(assert(listener.address.port)) .. "/", seen)
    serving:kill()
  end)
end

local function always(_: integer): boolean return true end

local WHOLE <const> = "HTTP/1.1 200 OK\r\nX-Is: whole\r\nContent-Length: 2\r\n\r\nok"

--- A request that may be sent twice goes again, once.
local function test_a_get_that_was_reset_goes_again_once()
  resetting({ "", WHOLE }, always, function(url: string, seen: {string})
    local got = assert(Http.get(url, { timeout_ns = Clock.seconds(5) }))
    assert(got.body == "ok" and #seen == 2, tostring(#seen))
  end)
  resetting({ "", "", WHOLE }, always, function(url: string, seen: {string})
    local got, why = Http.get(url, { timeout_ns = Clock.seconds(5) })
    assert(got == nil and why.errno == sys.ECONNRESET and #seen == 2, tostring(why))
  end)
end

--- The server may have acted on a POST.
local function test_a_post_that_was_reset_fails()
  resetting({ "", WHOLE }, always, function(url: string, seen: {string})
    local got, why = Http.request("POST", url, { timeout_ns = Clock.seconds(5), body = "x" })
    assert(got == nil and why.errno == sys.ECONNRESET and #seen == 1, tostring(why))
  end)
end

--- Reads a body whose connection is reset after 4000 bytes, then answers the request for the rest with `rest`. Returns
--- the body, or why it failed, and what the second request was.
local function cut(tag: string, rest: string): string, string
  local read, second = 0, ""
  local said = ""
  local first = ("HTTP/1.1 200 OK\r\nETag: %s\r\nContent-Length: %d\r\n\r\n%s"):format(tag, #BODY, BODY:sub(1, 4000))
  resetting({ first, rest }, function(i: integer): boolean return i > 1 or read >= 4000 end, function(url: string, seen: {string})
    local got <close> = assert(Http.open(url, { timeout_ns = Clock.seconds(5) }))
    while true do
      local chunk, why = got:read()
      if chunk == nil then
        said = if why.errno == sys.ECONNRESET then "reset" else tostring(why) end
        break
      end
      if chunk == false then break end
      said, read = said .. chunk, read + #chunk
    end
    second = seen[2] or ""
  end)
  return said, second
end

--- Returns the answer with `BODY` from the byte 4000 on, whose first line and range are as given.
local function answer(status: string, range: string, tag: string): string
  return ("HTTP/1.1 %s\r\nX-Is: whole\r\nETag: %s\r\nContent-Range: %s\r\nContent-Length: %d\r\n\r\n%s"):format(status, tag, range,
    #BODY - 4000, BODY:sub(4001))
end

local function test_a_body_that_was_reset_goes_on()
  local said, asked = cut('"a"', answer("206 Partial Content", "bytes 4000-9999/10000", '"a"'))
  assert(said == BODY, said:sub(1, 80))
  assert(asked:find("\r\nRange: bytes=4000-\r\n", 1, true) ~= nil and asked:find('\r\nIf-Range: "a"\r\n', 1, true) ~= nil, asked)
end

--- What may be another body is not joined to the first.
local function test_a_body_does_not_go_on_with_another_one()
  for _, case in ipairs({
      { '"a"', answer("200 OK", "bytes 4000-9999/10000", '"a"') },
      { '"a"', answer("206 Partial Content", "bytes 4000-9999/10000", '"b"') },
      { '"a"', answer("206 Partial Content", "bytes 4001-9999/10000", '"a"') },
      { '"a"', answer("206 Partial Content", "bytes 4000-9999/10001", '"a"') } }) do
    local said, asked = cut(case[1]!, case[2]!)
    assert(said == "reset" and asked ~= "", said)
  end
  local weak, asked = cut('W/"a"', answer("206 Partial Content", "bytes 4000-9999/10000", 'W/"a"'))
  assert(weak == "reset" and asked == "", weak .. asked)
end

--- The same over HTTP/2: the first connection leads to a server that resets it, and the second to one that answers.
local function test_a_get_over_http2_goes_again_once()
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    return { status = 200, body = tostring(req.version) .. assert(Stream.read_all(req.body)) }
  end }, function(address: Net.Address)
    resetting({ "" }, always, function(url: string)
      local dials = 0
      local port = assert(math.tointeger(tonumber(url:match(":(%d+)/$"))))
      local got = assert(Http.get(url, { timeout_ns = Clock.seconds(5), version = "2", dial = function(): (Net.Conn) | (nil, Failure)
        dials = dials + 1
        return Net.connect(if dials == 1 then Net.tcp("127.0.0.1", port) else address end)
      end }))
      assert(dials == 2 and got.status == 200, tostring(dials))
    end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end
