--- [`Tailscale.connect`] with `owned` where another user listens in the
--- daemon's place: a fake (internal/build/listen_fake.tl) that a root caller
--- starts as a user of its own. No test that is not root can make another
--- user's listener, so CI runs this in .github/scripts/root-tests.sh alone.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
local searchable = require("internal.build.searchable")
local sys = require("cosmic.sys")
-- Required, so the fake's main is of the test's closure.
local _ = require("internal.build.listen_fake")

Test.policy{
  profiles = { "system" },
  grants = { { path = "/usr/bin/setpriv", letters = "r" } },
  loopback = { "127.0.0.1" },
  requires = { "root", "loopback", "path:/usr/bin/setpriv" },
}

--- Runs a program as another user (util-linux).
local SETPRIV <const> = "/usr/bin/setpriv"

--- The user the listener runs as.
local OTHER <const> = 4242

local WAIT <const> = Clock.seconds(5)

--- A listener of a user neither root nor this one is refused at a port and
--- at a socket file, by name, and is sent nothing: not the token either.
local function test_a_daemon_of_another_user_is_refused_and_sent_nothing(tmp: string)
  searchable.open(tmp)
  local fake = assert(Fake.build(tmp .. "/fake", "internal.build.listen_fake"))
  local dir = tmp .. "/theirs"
  assert(Fs.mkdirs(dir))
  assert(sys.chown(dir, OTHER, OTHER))
  local path = dir .. "/ts.sock"
  local id = tostring(OTHER)
  local held <close> = assert(Child.start({ SETPRIV, "--reuid", id, "--regid", id, "--clear-groups", "--", fake, path },
    { timeout_ns = Clock.seconds(20), stdout = "stream" }))
  local line = Stream.lines(assert(held.stdout_stream)):each()
  local port = math.tointeger(tonumber(assert(line())))!
  local conn = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT }))
  assert(conn:peer_user() == OTHER, "the listener is not the other user's")
  assert(conn:close())
  local daemons: {Tailscale.Daemon} = { { port = port, token = "secret", owned = true, timeout_ns = WAIT },
    { socket = path, owned = true, timeout_ns = WAIT } }
  for i, daemon in ipairs(daemons) do
    local client = assert(Tailscale.connect(daemon))
    local who, why = client:whois("100.64.0.2:443")
    assert(who == nil, "another user's daemon was asked")
    local where = if i == 1 then "127.0.0.1:" .. tostring(port) else path end
    assert(why.message:find(where .. " is held by user 4242, not root", 1, true) ~= nil, tostring(why))
    assert(line() == "sent 0")
  end
end
