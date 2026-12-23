--- The HTTP client in Teal over a socket of the system's, whenever an
--- allocation fails: the walk of core/allocation_test.tl, whose replies
--- are scripted and so have no socket. A copy of this process serves,
--- for a refusal is of a whole process and would reach a server in this
--- one.

local status_of = require("internal.build.fork_fixture").status_of
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" }, loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- The path that ends the server.
local QUIT <const> = "/quit"

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Answers each request on `conn` with its own path, until the peer
--- ends it or the reply says so. Whether the server ends with it.
local function answer(conn: Net.Conn): boolean
  local held <close>: Net.Conn = conn
  local head = ""
  while true do
    local chunk, _ = held:read()
    if chunk == nil or chunk == false then return false end
    head = head .. chunk
    local over = head:find("\r\n\r\n", 1, true)
    if over ~= nil then
      local path = head:match("^GET (%S+) HTTP/1.1\r\n") or "no request"
      local closing = path:find("^/close") ~= nil
      local wrote, _ = held:write(("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n%s\r\n%s"):format(#path,
        if closing then "Connection: close\r\n" else "" end, path))
      if path == QUIT then return true end
      if not wrote or closing then return false end
      head = head:sub(over + 4)
    end
  end
end

--- Runs `body` with the URL of a server in a copy of this process, over
--- TLS where `secure`: one connection at a time, so a request that waits
--- while the client holds another open runs out of time.
local function serving(secure: boolean, body: function(base: string, opts: Http.GetOptions))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local certs = if secure then Tls.certs(Tls.static({ { cert = fixture("b.pem"), key = fixture("b.key") } })) else nil end
  local pid, why = process.fork(false)
  if pid == 0 then
    local over = false
    local served, _ = pcall(function()
      while not over do
        local conn = assert(server:accept())
        if certs == nil or conn:serve_tls(certs) then over = answer(conn) end
      end
    end)
    sys.exit(if served then 0 else 1 end)
  end
  assert(pid ~= nil, why)
  local base = (if secure then "https" else "http" end) .. "://127.0.0.1:" .. tostring(assert(server.address.port))
  local opts: Http.GetOptions = { timeout_ns = Clock.seconds(20), roots = if secure then "none" else nil end,
    ca = if secure then fixture("ca.pem") else nil end }
  local ran, raised = pcall(body, base, opts)
  if not ran then
    local _, _ = sys.kill(pid, sys.SIGKILL)
    local _ = status_of(pid)
    error(raised, 0)
  end
  collectgarbage("collect")
  assert(Http.get(base .. QUIT, opts))
  assert(status_of(pid) == 0, "the server failed")
end

--- One request of `path`, whose answer is that path.
local function get(base: string, path: string, opts: Http.GetOptions)
  local got = assert(Http.get(base .. path, opts))
  assert(got.status == 200 and got.body == path, ("the answer to %s was %q"):format(path, got.body))
end

--- Refuses each allocation of a request in turn, that one alone where
--- `once` and all after it too where not. No failure leaves a
--- descriptor, and the next request has the answer that is its own: a
--- connection cut in the middle of an answer is never kept.
local function walk(secure: boolean, path: string, once: boolean)
  serving(secure, function(base: string, opts: Http.GetOptions)
    -- What is made once and kept, and a connection kept.
    get(base, path, opts)
    get(base, path, opts)
    collectgarbage("collect")
    local before = testing.open_descriptors()
    local refusals = 0
    for after = 0, 1000000 do
      testing.fail_allocations(after, once)
      local ran, raised = pcall(get, base, path, opts)
      local refused = testing.allow_allocations()
      collectgarbage("collect")
      if refused == 0 then
        assert(ran, raised)
        break
      end
      refusals = refusals + 1
      get(base, path .. "?" .. tostring(after), opts)
      collectgarbage("collect")
      local left = testing.open_descriptors()
      assert(left == before, ("refusal %d left %d descriptors, not %d"):format(after, left, before))
    end
    assert(refusals > 50, "a request allocates")
  end)
end

local function test_a_refused_allocation_leaves_no_new_connection()
  walk(false, "/close", false)
end

local function test_one_refused_allocation_leaves_no_new_connection()
  walk(false, "/close", true)
end

local function test_a_refused_allocation_leaves_a_kept_connection_good()
  walk(false, "/kept", false)
end

local function test_one_refused_allocation_leaves_a_kept_connection_good()
  walk(false, "/kept", true)
end

local function test_a_refused_allocation_leaves_no_new_connection_over_tls()
  walk(true, "/close", false)
end

local function test_one_refused_allocation_leaves_no_new_connection_over_tls()
  walk(true, "/close", true)
end

local function test_a_refused_allocation_leaves_a_kept_connection_good_over_tls()
  walk(true, "/kept", false)
end

local function test_one_refused_allocation_leaves_a_kept_connection_good_over_tls()
  walk(true, "/kept", true)
end
