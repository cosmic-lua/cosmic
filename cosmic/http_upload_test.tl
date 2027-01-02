--- [`Http.OpenOptions.body`] as a [`Stream.Reader`]: a request body sent
--- as it is read, to cosmic's HTTP server in the same run, with a known
--- length or chunked, and the ways such a body fails the request.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Fs = require("cosmic.fs")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- How long a request here waits for what the server never fails to do.
local WAIT <const> = Clock.seconds(60)

--- Each test of a body runs over both.
local VERSIONS <const>: {Http.Version} = { "1.1", "2" }

--- A body of `chunks` chunks of `size` bytes each, made as it is read,
--- that fails with `fails` at its end when given in place of ending.
--- `peak_kb` is the most the Lua heap held, in KiB, at any read.
local class Made is Stream.Reader
  mut left: integer
  chunk: string
  fails?: string
  --- Fails with kind "cancelled", when set.
  mut cancels?: boolean
  --- Raises this in place of failing, when given.
  mut raises?: string
  --- Sleeps this long before each read, when given.
  mut delay_ns?: integer
  mut peak_kb: number

  function read(self, _?: integer): (string | false) | (nil, Failure)
    local kb = collectgarbage("count")
    if kb > self.peak_kb then self.peak_kb = kb end
    local delay = self.delay_ns
    if delay ~= nil then
      local slept, why = Clock.sleep(delay)
      if not slept then return nil, why end
    end
    if self.left == 0 then
      local raises = self.raises
      if raises ~= nil then error(raises) end
      local fails = self.fails
      if fails ~= nil and self.cancels == true then return nil, Failure.cancelled(fails) end
      if fails ~= nil then return nil, Failure.new(fails) end
      return false
    end
    self.left = self.left - 1
    -- A new string each time, as a file's reads are: one kept would not
    -- show in the heap.
    return self.chunk:rep(1, "")
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local function made(chunks: integer, size: integer, fails?: string): Made
  return { left = chunks, chunk = ("x"):rep(size), fails = fails, cancels = nil, raises = nil, delay_ns = nil, peak_kb = 0, skip = nil }
end

--- What the server took of one request.
local record Took
  method: string
  bytes: integer
  length?: integer
  --- The most the Lua heap held, in KiB, while the body was read.
  peak_kb: number
  body: string
end

--- Serves, answering each request with 200 once its whole body is read
--- (keeping at most its first 4096 bytes), and runs `fn` with the base
--- URL in a task of the server's run. Returns what each request sent.
local function serving(fn: function(base: string)): {Took}
  local list: mut {Took} = {}
  local troubles = assert(Server.serving({
    body_limit = function(_: Server.Request): integer? return math.maxinteger end,
    handle = function(req: Server.Request): Server.Reply
      local bytes = 0
      local peak = 0.0
      local start: mut {string} = {}
      while true do
        local chunk, why = req.body:read()
        if chunk == nil then error(why) end
        if chunk == false then break end
        bytes = bytes + #chunk
        local kb = collectgarbage("count")
        if kb > peak then peak = kb end
        if bytes <= 4096 then start[#start + 1] = chunk end
      end
      local took: Took = { method = req.method, bytes = bytes, length = req.length, body = table.concat(start), peak_kb = peak }
      list[#list + 1] = took
      return { status = 200, body = tostring(bytes) }
    end,
  }, function(address: Net.Address)
    fn("http://127.0.0.1:" .. tostring(assert(address.port)) .. "/")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  return list
end

--- The check of the todo: 100 MiB goes up while the Lua heap stays far
--- under it, read as it goes rather than whole.
local function test_a_large_body_is_sent_as_it_is_read()
  for _, version in ipairs(VERSIONS) do
    local size = 65536
    local chunks = 100 * 16
    local body = made(chunks, size)
    local took = serving(function(base: string)
      local got = assert(Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = body, body_length = chunks * size }))
      assert(got.status == 200, tostring(got.status))
      assert(got.body == tostring(chunks * size), got.body)
    end)
    assert(#took == 1 and took[1]!.method == "PUT", tostring(took[1] and took[1]!.method))
    assert(took[1]!.length == chunks * size, tostring(took[1]!.length))
    -- The server reads in the same process, so a body held whole anywhere
    -- on the way shows in its heap.
    assert(body.peak_kb < 32 * 1024, ("the heap reached %.0f KiB"):format(body.peak_kb))
    assert(took[1]!.peak_kb < 32 * 1024, ("the heap reached %.0f KiB as the server read"):format(took[1]!.peak_kb))
  end
end

local function test_a_body_without_a_length_is_sent()
  for _, version in ipairs(VERSIONS) do
    local body = Stream.from_string("hello, chunked world", 5)
    local took = serving(function(base: string)
      local got = assert(Http.request("POST", base, { timeout_ns = WAIT, version = version, body = body }))
      assert(got.status == 200, tostring(got.status))
    end)
    assert(took[1]!.method == "POST", took[1]!.method)
    assert(took[1]!.length == nil, tostring(took[1]!.length))
    assert(took[1]!.body == "hello, chunked world", took[1]!.body)
  end
end

local function test_an_open_response_is_read_while_its_body_goes()
  for _, version in ipairs(VERSIONS) do
    local took = serving(function(base: string)
      local response = assert(Http.open(base, { timeout_ns = WAIT, version = version, method = "PATCH", body = made(3, 10) }))
      local text = assert(Stream.read_all(response))
      assert(response:close())
      assert(text == "30", text)
    end)
    assert(took[1]!.method == "PATCH" and took[1]!.body == ("x"):rep(30), took[1]!.method)
  end
end

local function test_a_body_whose_read_fails_fails_the_request()
  for _, version in ipairs(VERSIONS) do
    local took = serving(function(base: string)
      local got, why = Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = made(2, 100, "the disk went away") })
      assert(got == nil, "the request succeeded")
      local message = tostring(why)
      assert(message:find("http: cannot read the request's body", 1, true) ~= nil, message)
      assert(message:find("the disk went away", 1, true) ~= nil, message)
    end)
    -- A body cut short is no whole body to the server.
    assert(#took == 0, "the server took a body of " .. tostring(took[1] and took[1]!.bytes))
  end
end

local function test_a_body_shorter_or_longer_than_its_length_fails_the_request()
  for _, version in ipairs(VERSIONS) do
    local took = serving(function(base: string)
      local got, _ = Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = made(2, 100), body_length = 300 })
      assert(got == nil, "a short body was sent")
      local long, too_long = Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = made(3, 100), body_length = 250 })
      assert(long == nil, "a long body was sent")
      assert(tostring(too_long):find("longer than opts.body_length, 250 bytes", 1, true) ~= nil, tostring(too_long))
    end)
    assert(#took == 0, "the server took a body of " .. tostring(took[1] and took[1]!.bytes))
  end
end

local function test_a_redirect_that_would_send_the_body_again_fails()
  for _, version in ipairs(VERSIONS) do
    local seen = 0
    local troubles = assert(Server.serving({
      handle = function(req: Server.Request): Server.Reply
        seen = seen + 1
        local _, _ = Stream.read_all(req.body)
        return { status = 307, headers = { ["Location"] = "/again" } }
      end,
    }, function(address: Net.Address)
      local base = "http://127.0.0.1:" .. tostring(assert(address.port)) .. "/"
      local got, why = Http.request("POST", base, { timeout_ns = WAIT, version = version, body = made(1, 10) })
      assert(got == nil, "the redirect was followed")
      assert(tostring(why):find("a redirect cannot resend a streamed opts.body", 1, true) ~= nil, tostring(why))
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
    assert(seen == 1, tostring(seen))
  end
end

local function test_a_body_that_raises_fails_the_request_not_the_run()
  for _, version in ipairs(VERSIONS) do
    local body = made(2, 100)
    body.raises = "the reader broke"
    local took = serving(function(base: string)
      local got, why = Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = body })
      assert(got == nil, "the request succeeded")
      assert(tostring(why):find("the reader broke", 1, true) ~= nil, tostring(why))
    end)
    assert(#took == 0, "the server took a body")
  end
end

--- The body reaches its length with its last chunk, and only the read
--- after it says it is longer: the server must not take it as whole.
local function test_a_body_found_longer_only_after_its_length_fails_the_request()
  for _, version in ipairs(VERSIONS) do
    local body = made(3, 100)
    body.delay_ns = Clock.ms(20)
    local took = serving(function(base: string)
      local got, why = Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = body, body_length = 200 })
      assert(got == nil, "the request succeeded")
      assert(tostring(why):find("longer than opts.body_length", 1, true) ~= nil, tostring(why))
    end)
    assert(#took == 0, "the server took a body of " .. tostring(took[1] and took[1]!.bytes))
  end
end

--- Each read waits, so there is nothing to send between chunks.
local function test_a_slow_body_arrives_whole()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  for _, version in ipairs(VERSIONS) do
    for _, length in ipairs({ 500, -1 }) do
      local body = made(5, 100)
      body.delay_ns = Clock.ms(30)
      local took = serving(function(base: string)
        local got = assert(Http.request("PUT", base, {
          timeout_ns = WAIT, version = version, body = body, body_length = if length >= 0 then length else nil end }))
        assert(got.body == "500", got.body)
      end)
      assert(took[1]!.bytes == 500, tostring(took[1]!.bytes))
    end
  end
end

local function test_a_file_is_sent_from_its_reader()
  for _, version in ipairs(VERSIONS) do
    local dir = assert(Fs.mkdtemp("upload"))
    local path = dir .. "/upload"
    local text = ("0123456789"):rep(100000)
    assert(Fs.write(path, text))
    local file = assert(Stream.open(path))
    local took = serving(function(base: string)
      local got = assert(Http.request("PUT", base, { timeout_ns = WAIT, version = version, body = file, body_length = #text }))
      assert(got.body == tostring(#text), got.body)
    end)
    assert(file:close())
    assert(took[1]!.bytes == #text and took[1]!.body == text:sub(1, #took[1]!.body), tostring(took[1]!.bytes))
  end
end

--- A Reader's own "cancelled" failure (a read a signal interrupted) is
--- a failure of the body like any other: the server must not take what
--- came before it as the whole body.
local function test_a_reader_failing_as_cancelled_fails_the_request()
  for _, version in ipairs(VERSIONS) do
    local body = made(2, 100, "interrupted")
    body.cancels = true
    local took = serving(function(base: string)
      local got, why = Http.request("POST", base, { timeout_ns = WAIT, version = version, body = body })
      assert(got == nil, "the request succeeded")
      assert(tostring(why):find("cannot read the request's body", 1, true) ~= nil, tostring(why))
    end)
    assert(#took == 0, "the server took a body of " .. tostring(took[1] and took[1]!.bytes))
  end
end

--- Calls Http.request with `opts`, returning what it raised, or "".
local function raised(opts: Http.RequestOptions): string
  local ok, why = pcall(function()
    local _, _ = Http.request("PUT", "http://127.0.0.1:9/", opts)
  end)
  if ok then return "" end
  return tostring(why)
end

local function test_a_streamed_body_refuses_what_would_send_it_twice_or_nowhere()
  local outside = raised({ timeout_ns = WAIT, body = made(1, 1) })
  assert(outside:find("needs a task of Poll.run", 1, true) ~= nil, outside)
  Poll.run(function()
    local retried = raised({ timeout_ns = WAIT, body = made(1, 1), retry = { attempts = 2 } })
    assert(retried:find("opts.retry cannot resend", 1, true) ~= nil, retried)
    local headed: string = ""
    local ok, why = pcall(function()
      local _, _ = Http.open("http://127.0.0.1:9/", { timeout_ns = WAIT, method = "HEAD", body = made(1, 1) })
    end)
    if not ok then headed = tostring(why) end
    assert(headed:find("a HEAD request sends no body", 1, true) ~= nil, headed)
    local lengthed = raised({ timeout_ns = WAIT, body = "abc", body_length = 3 })
    assert(lengthed:find("opts.body_length is for a Stream.Reader body", 1, true) ~= nil, lengthed)
  end)
end

--- What ends the request while its body's Reader waits is the request's end, and not the Reader, which that end cancels:
--- a timeout is a timeout, and a 303 is followed.
local function test_a_waiting_body_does_not_hide_how_the_request_ended()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  for _, version in ipairs(VERSIONS) do
    local troubles = assert(Server.serving({
      handle = function(req: Server.Request): Server.Reply
        if req.target == "/next" then return { status = 200, body = "followed" } end
        if req.target == "/303" then
          return { status = 303, headers = { ["Location"] = "/next" } }
        end
        local _, _ = Stream.read_all(req.body)
        return { status = 200 }
      end,
    }, function(address: Net.Address)
      local base = "http://127.0.0.1:" .. tostring(address.port)
      local slow = made(5, 10)
      slow.delay_ns = Clock.seconds(5)
      local got, why = Http.request("POST", base .. "/", { timeout_ns = Clock.ms(300), version = version, body = slow })
      assert(got == nil and why.kind == "timeout", version .. ": " .. tostring(why))
      local waiting = made(5, 10)
      waiting.delay_ns = Clock.seconds(5)
      local followed = assert(Http.request("POST", base .. "/303", { timeout_ns = WAIT, version = version, body = waiting }))
      assert(followed.body == "followed", followed.body)
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
  end
end
