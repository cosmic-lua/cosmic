--- Worked examples for [`cosmic.tls`]. `cosmic docs` shows each under the symbol it demonstrates, and `cosmic test`
--- runs them like any other test (see the `examples` table in doc/design.md). The certificates are from testdata/tls,
--- issued by their own CA.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Time = require("cosmic.time")
local Tls = require("cosmic.tls")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local record Example
end

--- The certificate and key of a server named localhost.
local function pair(): Tls.Pair
  return { cert = assert(Fs.read("testdata/tls/a.pem")), key = assert(Fs.read("testdata/tls/a.key")) }
end

--- A server and a client of a private CA. The client trusts that CA alone,
--- and checks that the certificate names the host it asked for: under another
--- name the connection fails.
function Example.client()
  local client = assert(Tls.client({ roots = "none", ca = assert(Fs.read("testdata/tls/ca.pem")) }))
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ pair() })),
    timeout_ns = Clock.seconds(5),
    serve = function(conn: Net.Conn)
      -- The first read or write runs the handshake, so a client that refused the connection fails here.
      local wrote, why = conn:write("hello\n")
      if not wrote then print("a client left: " .. tostring(why)) end
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local address = assert(addresses[1])
      local conn <close> = assert(Net.connect(address,
        { tls = client, server_name = "localhost", timeout_ns = Clock.seconds(5) }))
      local said = Stream.lines(conn):next()
      local info = assert(conn:tls())
      print(said, info.version, info.group) -- hello  TLSv1.3  X25519MLKEM768
      assert(said == "hello" and info.version == "TLSv1.3" and assert(info.peer).verified)
      local none, why = Net.connect(address,
        { tls = client, server_name = "other.example", timeout_ns = Clock.seconds(5) })
      print(none, why)
      assert(none == nil and tostring(why):find("does not match", 1, true) ~= nil, tostring(why))
      server:stop()
    end,
  })
end

--- Which hosts a certificate is for, and when it ends.
function Example.leaf()
  local leaf = assert(Tls.leaf(pair().cert))
  print(table.concat(leaf.names, " "), Time.format_date(leaf.not_after_ns)) -- localhost *.a.test  2126-01-01
  assert(leaf.names[1] == "localhost" and leaf.names[2] == "*.a.test")
  assert(leaf.not_before_ns < leaf.not_after_ns)
end

--- Certificates obtained from a source for a server's `tls`. The server loads them at startup and renews them at
--- `renews_at`, before they expire. Here, calling `load` stands in for startup.
function Example.certs()
  local asked = 0
  local certs = Tls.certs(function(_min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
    asked = asked + 1
    return { pair() }
  end)
  assert(asked == 0 and certs:renews_at() == nil)
  assert(certs:load())
  local leaf = assert(certs:leaves()[1])
  assert(asked == 1 and assert(certs:renews_at()) < leaf.not_after_ns)
end

return Example
