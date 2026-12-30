--- A client of 9P2000.L that asks one message at a time, for the tests of a disk at a socket
--- (internal/cosmic/disk_server_test.tl, cmd/cosmic/disk_tool_test.tl). Test support.

local type Net = require("cosmic.net")
local disk_server = require("internal.cosmic.disk_server")
local ninep = require("internal.cosmic.ninep")

local record ninep_fixture
end

--- Sends the message of `kind` with `values` on `conn`, and returns the reply.
function ninep_fixture.ask(conn: Net.Conn, kind: integer, values: {ninep.Value}): ninep.Message
  assert(conn:write(ninep.encode(kind, 1, values)))
  return assert(disk_server.receive(conn, ninep.MOST))
end

--- Walks the fid 0 to the new fid 1 through `names` on `conn`, and returns the reply.
function ninep_fixture.walk(conn: Net.Conn, names: {string}): ninep.Message
  assert(conn:write(ninep.walk(1, 0, 1, names)))
  return assert(disk_server.receive(conn, ninep.MOST))
end

--- Agrees on the version on `conn`, and attaches the fid 0 to the root.
function ninep_fixture.attach(conn: Net.Conn)
  assert(ninep_fixture.ask(conn, ninep.Tversion, { ninep.MSIZE, ninep.VERSION }):str(2) == ninep.VERSION)
  assert(ninep_fixture.ask(conn, ninep.Tattach, { 0, ninep.NOFID, "", "", 0 }).type == ninep.Rattach)
end

return ninep_fixture
