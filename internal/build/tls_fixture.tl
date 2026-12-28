--- Certificates and keys from testdata/tls, for a test that grants itself that directory
--- (`{ path = "testdata/tls", letters = "r" }`). [`internal.build.https_fixture`] provides an https server that
--- presents a certificate; it is separate so a test of files alone reaches no server.

local Fs = require("cosmic.fs")
local Tls = require("cosmic.tls")

local record tls_fixture
end

--- Returns the contents of file `name` in testdata/tls. The directory's README says how each file was made.
function tls_fixture.read(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Returns the certificate `<name>.pem` and its key. "a" is for localhost and *.a.test, and "b" is for 127.0.0.1;
--- both are issued by ca.pem. "client" is a client certificate issued by client-ca.pem. "explicit" is also a client
--- certificate, with the intermediate issued by explicit-ca.pem.
function tls_fixture.pair(name: string): Tls.Pair
  return { cert = tls_fixture.read(name .. ".pem"), key = tls_fixture.read(name .. ".key") }
end

--- Returns loaded server certificates with pair "a" (localhost, *.a.test).
function tls_fixture.certs(): Tls.Certs
  local made = Tls.certs(Tls.static({ tls_fixture.pair("a") }))
  assert(made:load())
  return made
end

return tls_fixture
