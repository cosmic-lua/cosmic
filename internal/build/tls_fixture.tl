--- The certificates and keys of testdata/tls, for a test that grants
--- itself that directory (`{ path = "testdata/tls", letters = "r" }`).
--- An https server that presents one is [`internal.build.https_fixture`]'s,
--- apart from here so that a test of files alone reaches no server.

local Fs = require("cosmic.fs")
local Tls = require("cosmic.tls")

local record tls_fixture
end

--- The file `name` of testdata/tls; its README says how each was made.
function tls_fixture.read(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- The certificate `<name>.pem` and its key: "a" is for localhost and
--- *.a.test and "b" for 127.0.0.1, both issued by ca.pem, and "client"
--- is a client's, issued by client-ca.pem. "explicit" is a client's too,
--- with the intermediate that explicit-ca.pem issued.
function tls_fixture.pair(name: string): Tls.Pair
  return { cert = tls_fixture.read(name .. ".pem"), key = tls_fixture.read(name .. ".key") }
end

--- The certificates of a server with A's pair (localhost, *.a.test), loaded.
function tls_fixture.certs(): Tls.Certs
  local made = Tls.certs(Tls.static({ tls_fixture.pair("a") }))
  assert(made:load())
  return made
end

return tls_fixture
