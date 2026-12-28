--- An https server of a test's own run, presenting testdata/tls's b.pem.
--- A test that starts it declares the loopback and grants itself
--- `testdata/tls`.

local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")

local record https_fixture
end

--- Serves b.pem on 127.0.0.1 while `body` runs, calling `handle` for each request. `body` runs in a task of the
--- server's run and receives the server's https origin (a URL with no path and no trailing slash). `opts` configures
--- the server handshake, as in [`Tls.certs`].
function https_fixture.serving(handle: function(Server.Request): Server.Reply, body: function(origin: string),
                               opts?: Tls.CertsOptions)
  local troubles = assert(Server.serving({
    tls = Tls.certs(Tls.static({ TlsFixture.pair("b") }), opts),
    handle = handle,
  }, function(address: Net.Address)
    body("https://127.0.0.1:" .. tostring(assert(address.port)))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

return https_fixture
