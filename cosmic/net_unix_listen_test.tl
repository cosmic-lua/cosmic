--- A unix listener's `mode` and `stale` ([`Net.ListenOptions`]): the
--- socket file's permission bits hold before it listens, and a stale
--- socket file's name is taken where asked, never a live server's, a
--- file of another kind or a symlink.
local unix_socket = require("internal.build.unix_socket")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- A network namespace of the worker's own, which a unix socket needs to
--- be held; the tests make their own socket files.
Test.policy{ loopback = { "127.0.0.1" } }

--- A socket file at `path` at which nothing listens: a listener's,
--- moved aside while it listened (so its close leaves it), then moved
--- back.
local function stale_at(tmp: string, path: string)
  local aside = tmp .. "/aside.sock"
  do
    local _server <close> = assert(Net.listen(Net.unix(path)))
    assert(sys.rename(path, aside))
  end
  assert(sys.rename(aside, path))
  local conn, why = Net.connect(Net.unix(path))
  assert(conn == nil and tostring(why) == path .. ": Connection refused", why)
end

--- The permission bits and identity of what is at `path`, no link followed.
local function seen(path: string): sys.Stat
  return assert(sys.lstat(path))
end

--- The bits are set between the bind and the listen, which no test can
--- watch: this one reads them once it listens, and the umask as it was.
local function test_mode_sets_the_socket_files_bits(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local before = sys.umask(0x12)
  local path = tmp .. "/m.sock"
  local server, why = Net.listen(Net.unix(path), { mode = 0x180 })
  local after = sys.umask(before)
  assert(server ~= nil, why)
  local _server <close> = server
  assert(after == 0x12, "the umask changed")
  local st = seen(path)
  assert(st.kind == "socket" and (st.mode & 0x1ff) == 0x180, ("%o"):format(st.mode))
  local _conn <close> = assert(Net.connect(server.address))
  local _accepted <close> = assert(server:accept())
end

--- Linux checks a socket file's bits at each connect: with none, even
--- its owner is refused (root is not).
local function test_a_socket_file_without_bits_refuses_a_connect_on_linux(tmp: string)
  unix_socket.skip_if_refused(tmp)
  if assert(sys.uname()).sysname ~= "Linux" or sys.geteuid() == 0 then
    Test.skip("Linux checks the bits, for any user but root")
  end
  local path = tmp .. "/none.sock"
  local _server <close> = assert(Net.listen(Net.unix(path), { mode = 0 }))
  local conn, why = Net.connect(Net.unix(path))
  assert(conn == nil and tostring(why) == path .. ": Permission denied", why)
end

local function test_replace_takes_a_stale_socket_files_name(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local server <close> = assert(Net.listen(Net.unix(path), { stale = "replace", mode = 0x180 }))
  assert((seen(path).mode & 0x1ff) == 0x180)
  local _conn <close> = assert(Net.connect(server.address))
  local _accepted <close> = assert(server:accept())
end

--- The default refuses any file at the path, a stale socket file
--- included, and says `stale` would take a stale one's name.
local function test_refuse_leaves_a_stale_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local ino = seen(path).ino
  local refusing: {Net.ListenOptions} = { {}, { stale = "refuse" } }
  for _, opts in ipairs(refusing) do
    local server, why = Net.listen(Net.unix(path), opts)
    assert(server == nil and sys.errno_name(why.errno) == "EADDRINUSE", why)
    assert(tostring(why) == path .. ": Address in use (a file is there: stale = \"replace\" replaces a socket file " ..
        "with no listening server)", why)
  end
  assert(seen(path).ino == ino, "the stale socket file was removed")
end

local function test_replace_refuses_a_live_server(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/live.sock"
  local live <close> = assert(Net.listen(Net.unix(path)))
  local ino = seen(path).ino
  local server, why = Net.listen(Net.unix(path), { stale = "replace" })
  assert(server == nil and sys.errno_name(why.errno) == "EADDRINUSE", why)
  assert(tostring(why) == path .. ": Address in use (a server is listening there, or the file changed during " ..
      "the check)", why)
  assert(seen(path).ino == ino, "the live server's socket file was removed")
  local _conn <close> = assert(Net.connect(live.address))
  local _accepted <close> = assert(live:accept())
end

--- A file of another kind is left, and so is a symlink, even to a stale
--- socket file: it is never followed.
local function test_replace_refuses_a_file_that_is_no_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local regular = tmp .. "/regular"
  assert(Fs.write(regular, "mine"))
  local target = tmp .. "/target.sock"
  stale_at(tmp, target)
  local link = tmp .. "/link.sock"
  assert(Fs.symlink(target, link))
  local hint = ": Not a socket (the file there is not a socket file: stale = \"replace\" removes only a socket file with " ..
    "no listening server)"
  for _, path in ipairs({ regular, link }) do
    local server, why = Net.listen(Net.unix(path), { stale = "replace" })
    assert(server == nil and sys.errno_name(why.errno) == "ENOTSOCK" and tostring(why) == path .. hint, why)
  end
  assert(assert(Fs.read(regular)) == "mine")
  assert(seen(link).kind == "link" and seen(target).kind == "socket")
end

--- A symlink that leads to no file takes the name too, and no socket file is made where it leads.
local function test_a_link_to_no_file_takes_the_name(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local link = tmp .. "/link.sock"
  assert(Fs.symlink(tmp .. "/gone.sock", link))
  for stale, wanted in pairs({ refuse = "EADDRINUSE", replace = "ENOTSOCK" }) do
    local server, why = Net.listen(Net.unix(link), if stale == "replace" then { stale = "replace" } else nil end)
    assert(server == nil and sys.errno_name(why.errno) == wanted, why)
    assert(not assert(Fs.status(tmp .. "/gone.sock")).exists, stale)
  end
  assert(seen(link).kind == "link")
end

--- A mode out of range is a programmer's error, and raises, from
--- [`Net.listen`] and from [`Net.serve`] before it listens.
local function test_a_mode_out_of_range_raises(tmp: string)
  local path = tmp .. "/bad.sock"
  for _, mode in ipairs({ -1, 0x200 }) do
    local ok, why = pcall(function() local _, _ = Net.listen(Net.unix(path), { mode = mode }) end)
    assert(not ok and tostring(why):find("net: mode must be an integer from 0 to 0x1ff", 1, true) ~= nil, tostring(why))
    local served, served_why = pcall(function()
      local _, _ = Net.serve{ listeners = { Net.unix(path) }, listen = { mode = mode }, serve = function(_: Net.Conn)
      end }
    end)
    assert(not served and tostring(served_why):find("net: spec.listen.mode must be ", 1, true) ~= nil,
      tostring(served_why))
  end
  assert(not assert(Fs.status(path)).exists, "a listener was made")
end

--- [`Net.serve`] listens at each of its listeners as `listen` says.
local function test_serve_listens_as_listen_says(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/served.sock"
  stale_at(tmp, path)
  local bits = -1
  assert(Net.serve{
    listeners = { Net.unix(path) },
    listen = { mode = 0x180, stale = "replace" },
    serve = function(_: Net.Conn) end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      bits = seen(path).mode & 0x1ff
      server:stop()
    end,
  })
  assert(bits == 0x180, ("%o"):format(bits))
end

--- A path too long to bind whole is bound from its directory: its stale
--- file is asked and removed from there too, and its bits set.
local function test_replace_and_mode_hold_for_a_long_path(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local dir = tmp .. "/" .. string.rep("d", 100)
  assert(Fs.mkdirs(dir))
  local path = dir .. "/long.sock"
  stale_at(dir, path)
  local server <close> = assert(Net.listen(Net.unix(path), { stale = "replace", mode = 0x180 }))
  assert((seen(path).mode & 0x1ff) == 0x180)
  local _conn <close> = assert(Net.connect(server.address))
  local _accepted <close> = assert(server:accept())
  local live, why = Net.listen(Net.unix(path), { stale = "replace" })
  assert(live == nil and sys.errno_name(why.errno) == "EADDRINUSE", why)
end

--- A stale file whose bits refuse this user's connect is not known to be
--- stale, and is left: the failure is the connect's own.
local function test_replace_leaves_a_file_it_may_not_ask(tmp: string)
  unix_socket.skip_if_refused(tmp)
  if assert(sys.uname()).sysname ~= "Linux" or sys.geteuid() == 0 then
    Test.skip("Linux checks the bits, for any user but root")
  end
  local path = tmp .. "/shut.sock"
  stale_at(tmp, path)
  assert(Fs.chmod(path, 0))
  local server, why = Net.listen(Net.unix(path), { stale = "replace" })
  assert(server == nil and tostring(why) == path .. ": Permission denied", why)
  assert(seen(path).kind == "socket")
end

--- A TCP listener ignores both.
local function test_a_tcp_listener_ignores_mode_and_stale()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { mode = 0, stale = "replace" }))
  local _conn <close> = assert(Net.connect(server.address))
  local _accepted <close> = assert(server:accept())
end
