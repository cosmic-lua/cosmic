--- Stream sockets listen, accept and connect, then read and write as a
--- [`cosmic.stream`] Reader and Writer. [`Net.resolve`] looks a host name
--- up, as the system's resolver would, and returns every address it has;
--- [`Net.lookup`] returns a name's records of one type, such as SRV or TXT.
---
---     local server <close> = assert(Net.listen(Net.unix(dir .. "/app.sock")))
---     local conn <close> = assert(server:accept())
---     local lines = Stream.lines(conn) -- holds what it read past a line: see `rest`
---     local line = lines:next()
---
--- An address's `kind` selects its fields: "unix" takes a socket file's
--- path; "tcp" and "udp" take a numeric host and port.
---
---     local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
---     local port = server.address.port -- the one the kernel chose
---
--- A server at a fixed socket file that only its own user may reach,
--- which takes the file's name from a server of its own that died
--- without removing it, is [`ListenOptions`]' `mode` and `stale`:
---
---     local opts: Net.ListenOptions = { mode = 0x180, stale = "replace" }
---     local server <close> = assert(Net.listen(Net.unix("/run/app/app.sock"), opts))
---
--- A connection is one object for both directions; `shutdown("write")`
--- tells the peer the end of what was sent while its response is still
--- read. That suits a protocol whose request ends at end of file. After a
--- framed request (HTTP, a length prefix) do not half-close: a server may
--- take the half-close as the client closing and send no reply. HTTP over
--- a unix socket is [`Http.request`] with `via`. The direction is a
--- [`Net.Shutdown`], one of "read", "write" or "both", and any other
--- string does not compile.
---
--- Every wait -- to connect, to accept, to read -- lasts at most the
--- object's timeout (no limit by default; [`set_timeout`] changes it),
--- and so does a whole write, however many waits it takes, so that a
--- peer taking a byte a wait cannot hold one for ever. Each fails with
--- [`Poll.TIMEOUT`], and ends with
--- "interrupted", within a tenth of a second, when the innermost open
--- [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM, as [`cosmic.http`]'s do
--- outside a task. A listener's and a UDP socket's methods, and a
--- connection's `read`, `write` and `close`, return these as a [`Failure`] with the same
--- message: of kind "timeout" for a timeout, "cancelled" for
--- "interrupted" and "cancelled".
---
--- In a task of [`Poll.run`] ([`cosmic.poll`]), a wait to connect, to
--- accept, to read or to write waits through the run, so its other
--- tasks go on meanwhile: a server serves each connection in a task of
--- its own. A cancelled task's wait there fails "cancelled", and a
--- signal does not end one. A cancelled task's accept, receive and read
--- fail so even where they would not wait. Anywhere else a wait holds
--- the thread until it ends.
---
--- [`Net.serve`] is that server, for any protocol: a function of a
--- connection, run for each one accepted at any of its listeners, whose
--- failure closes that connection alone.
---
--- [`Net.datagram`] binds a UDP socket, which sends and receives whole
--- datagrams, each to or from an address of its own, with no connection
--- and no promise that one arrives.
---
---     local socket <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
---     assert(socket:send("ping", Net.udp("127.0.0.1", 9000)))
---     local packet = assert(socket:receive(Clock.seconds(1)))
---
--- A UDP socket takes part in multicast. `join` makes it a member of a
--- group, whose datagrams it then receives at its port, and
--- [`set_multicast`] says how the ones it sends to a group leave. Every such
--- call names an interface the same way, as `via`: one of the interface's
--- IPv4 addresses for IPv4, the interface's index for IPv6, and nil for
--- the interface the system chooses. [`Net.interfaces`] lists both.
---
---     local socket <close> = assert(Net.datagram(Net.udp("0.0.0.0", 5353), { shared = true }))
---     assert(socket:join("224.0.0.251", "192.0.2.7"))
---     assert(socket:set_multicast({ via = "192.0.2.7", hops = 1 }))

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
-- Only the type: the DNS codec loads where a program looks a record up.
local type Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local errors = require("internal.cosmic.errors")
local Resolver = require("internal.cosmic.resolver")
local ResolverConfig = require("internal.cosmic.resolver_config")
local Connection = require("internal.cosmic.connection")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")
local Tls = require("cosmic.tls")
local Waits = require("internal.cosmic.waits")

--- The raw module behind this one lives under the reserved
--- `internal.cosmic.` namespace, which only cosmic's own tree may require.
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")

local waited = Connection.waited

--- Asked each time before a call takes a connection or a datagram: one
--- that finds its answer there never waits, where a cancel is otherwise
--- seen, and one whose wait has ended may be cancelled before it goes on.
local task_cancelled = assert(Waits.cancelled, "net: cosmic.poll sets cancelled as it loads")

--- Called before accept or receive takes anything: a loop whose socket
--- always has something queued never waits, so no other task could run to
--- cancel it. The socket's timeout is read before it, for another task
--- may set that meanwhile, and whether it is open after it.
local give_way = assert(Waits.give_way, "net: cosmic.poll sets give_way as it loads")

-- How a listener is made: a class ([`SocketListener`]) implementing the
-- public interface it is returned as, so one costs one table and no
-- closure: its methods are defined once, on the class, which an object
-- reaches through `__index`, and its state is in fields. (A connection is
-- the class [`Connection.Conn`] of internal/cosmic/connection.tl.) The
-- note on how an object is made in cosmic/stream.tl says why Teal makes
-- the public types interfaces. One dropped unclosed needs no __gc: its
-- socket, which only the object holds, is closed by the collector.

--- What `address` is called in a failure: its path, or its host and
--- port, an IPv6 host in brackets.
local function named(address: raw_socket.Address): string
  if address.kind == "unix" then
    local path = assert(address.path, "a unix address has the path Net.unix gave it")
    return path
  end
  return Ip.authority(assert(address.host), address.port)
end

--- What a failed call says: its own words for a deadline or a signal, the
--- bound a name too long ran past, what a host must be, and why a
--- connect to a unix listener failed with EAGAIN (its backlog is full),
--- which errno's words leave unsaid.
local function said(trouble: string, errno: integer, address?: raw_socket.Address): string
  if errno == raw.ETIMEDOUT then return Poll.TIMEOUT end
  if errno == raw.EINTR then return Poll.INTERRUPTED end
  if errno == raw.ENAMETOOLONG then
    return trouble .. " (a socket file's own name may be at most " ..
      tostring(raw.SOCKET_NAME_MAX) .. " bytes here)"
  end
  if errno == raw.EAGAIN and address ~= nil and address.kind == "unix" then
    return trouble .. " (the listener is busy: its backlog is full)"
  end
  if errno == raw.EINVAL and address ~= nil and address.kind ~= "unix" then
    return trouble .. " (not a numeric IPv4 or IPv6 address: a name is not looked up, " ..
      "nor an IPv6 scope read)"
  end
  return trouble
end

--- The failure of a call that failed with `errno`, 0 where no system call
--- did, worded `text`.
local function refusal(errno: integer, text: string): Failure
  -- An interrupted call was stopped, as `said` words it.
  return if errno ~= 0 and errno ~= raw.EINTR then Failure.system(errno, nil, text) else Failure.of_words(text) end
end

--- A socket listening at an address, returned by [`Net.listen`].
local class SocketListener
  --- Where it listens.
  address: raw_socket.Address
  --- Internal: the socket, its descriptor and whether it is open. No caller reads or writes them. A listener in a web page
  --- has no socket.
  socket?: raw_socket.Socket
  --- Internal: see `socket`.
  fd: integer
  --- Internal: see `socket`.
  mut open: boolean
  -- Set by [`set_timeout`], and given to each connection accepted after.
  -- Nil for no limit.
  mut limit?: integer

  --- Sets how long `accept` waits by default, in nanoseconds, from 0;
  --- nil for no limit. A value no wait can last raises, naming
  --- `timeout_ns`, at the caller. The connections accepted after start
  --- with the same.
  function set_timeout(self, timeout_ns: integer?)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    self.limit = timeout_ns
  end

  --- The next connection, waiting for one as long as `timeout_ns`
  --- (this call's, or the listener's). Nil and a [`Failure`] where none
  --- comes: of kind "timeout" when the wait ends, "cancelled" in a task of
  --- [`Poll.run`] that is cancelled or for a signal a [`Signal.guard`]
  --- caught (message "interrupted"), "closed" for a closed listener, else
  --- "system", with the errno and the system's words. A cancelled task's call fails so even
  --- where a connection is there to take, and leaves it to the next call.
  function accept(self, timeout_ns?: integer): (Connection.Conn) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    timeout_ns = timeout_ns or self.limit
    give_way()
    local fd = self.fd
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.closed("net: the listener is closed") end
      if self.socket == nil then
        local connection, trouble = Pages.accept(self.address, self.limit)
        if connection ~= nil then return connection end
        if trouble.errno ~= raw.EAGAIN then return nil, trouble end
      else
        local connection, why, errno = raw.accept(fd)
        if connection ~= nil then return Connection.new(connection, self.limit) end
        if errno ~= raw.EAGAIN then return nil, refusal(errno, said(why, errno)) end
      end
      local ready, waiting = waited(fd, false, timeout_ns)
      if not ready then return nil, waiting end
    end
  end

  --- Stops listening. A unix listener removes its socket file too,
  --- unless another file has taken the name since. Safe to call more
  --- than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    Poll.closing(self.fd)
    local socket = self.socket
    if socket == nil then
      local ok, why, errno = sys.close(self.fd)
      if not ok then return nil, refusal(errno, named(self.address) .. ": " .. why) end
      return true
    end
    local ok, why, errno = socket:close()
    if not ok then return nil, refusal(errno, named(self.address) .. ": " .. why) end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The most bytes one UDP datagram holds.
local DATAGRAM_MAX <const> = 65535

--- The largest index [`checked_via`] takes: what the system's `int` holds.
local INDEX_MAX <const> = 2147483647

--- How a [`Net.Datagram`] sends to a multicast group, given to its
--- [`set_multicast`]. A field left nil leaves that setting as it is.
local record Multicast
  --- The interface the datagrams leave by: one of its IPv4 addresses
  --- for a socket bound to an IPv4 address, its index for one bound to an
  --- IPv6 address ([`Net.interfaces`] lists both).
  via?: string | integer
  --- How many hops a datagram lives, from 0 to 255 (IPv4's TTL, IPv6's
  --- hop limit): 1, the system's default, keeps it on the interface's own
  --- network, and 0 on this machine.
  hops?: integer
  --- Whether this machine's own members of the group receive the
  --- datagrams too, this socket among them if it joined. They do by the
  --- system's default. On Linux, what leaves by a loopback interface
  --- reaches them whatever this says.
  loop?: boolean
end

--- Raises, `level` above the caller, for a `via` that names no interface
--- as its family does: an index for IPv6, an address for IPv4.
local function checked_via(via: (string | integer)?, ipv6: boolean, level: integer)
  if via == nil then return end
  if ipv6 then
    if not via is integer or via < 1 or via > INDEX_MAX then
      error("net: for IPv6, via must be an interface index (an integer from 1)", level + 1)
    end
  elseif not via is string then
    error("net: for IPv4, via must be an interface IPv4 address (a string)", level + 1)
  end
end

--- What a refused membership says: errno's words, and for EINVAL what
--- they leave unsaid.
local function membership_trouble(group: string, why: string, errno: integer): string
  if errno == raw.EINVAL then
    return group .. ": " .. why .. " (the group must be a numeric IPv4 or IPv6 multicast address, " ..
      "and an IPv4 interface a numeric address)"
  end
  return group .. ": " .. why
end

--- A bound UDP socket, returned by [`Net.datagram`]. A class, so a
--- `<close>` local holds one. One dropped unclosed needs no __gc: its
--- socket, which only the object holds, is closed by the collector.
local class UdpSocket
  --- Where it is bound, with the port the kernel chose for port 0.
  address: raw_socket.Address
  --- Internal: the socket, its descriptor and whether it is open. No caller reads or writes them.
  socket: raw_socket.Socket
  --- Internal: see `socket`.
  fd: integer
  --- Internal: see `socket`.
  mut open: boolean
  -- Set by [`set_timeout`]. Nil for no limit.
  mut limit?: integer

  --- Sets how long `send` and `receive` wait by default, in nanoseconds,
  --- from 0; nil for no limit. A value no wait can last raises, naming
  --- `timeout_ns`, at the caller.
  function set_timeout(self, timeout_ns: integer?)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    self.limit = timeout_ns
  end

  --- Sends `data`, possibly empty, as one datagram to `to`, a
  --- [`Net.udp`] address: true once the system has taken it whole, which
  --- says nothing of its arrival. Nil and a [`Failure`] sends none of
  --- it: of kind "timeout" when the wait ends, "cancelled" in a task of
  --- [`Poll.run`] that is cancelled or for a caught signal, "closed" for
  --- a closed socket, else "system", with the errno. Raises on `data` over
  --- 65535 bytes and on an address of another kind or with a port past
  --- 65535.
  function send(self, data: string, to: raw_socket.Address): (true) | (nil, Failure)
    -- mutation: redundant: raw.sendto (core/socket.c) raises on a datagram over 65535 bytes too
    if #data > DATAGRAM_MAX then
      error("net: a datagram holds at most " .. tostring(DATAGRAM_MAX) .. " bytes", 2)
    end
    local host, port = to.host, to.port
    if to.kind ~= "udp" or not host is string or math.type(port) ~= "integer" or port == nil or
        port < 0 or port > 65535 then
      error("net: a datagram is sent to a udp address, from Net.udp, whose host is a string and " ..
          "port an integer from 0 to 65535", 2)
    end
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    local fd = self.fd
    while true do
      local ok, why, errno = raw.sendto(fd, data, to)
      if ok then return true end
      if errno ~= raw.EAGAIN then return nil, refusal(errno, said(why, errno, to)) end
      local ready, waiting = waited(fd, true, self.limit)
      if not ready then return nil, waiting end
      if not self.open then return nil, Failure.closed("net: the socket is closed") end
    end
  end

  --- The next datagram whole, with the address it came from, waiting for
  --- one as long as `timeout_ns` (this call's, or the socket's). Nil and a
  --- [`Failure`] where none comes: of kind "timeout" when the wait ends,
  --- "cancelled" in a task of [`Poll.run`] that is cancelled or for a
  --- caught signal, "closed" for a closed socket, else "system", with
  --- the errno. A cancelled task's call fails so even
  --- where a datagram is there to take, and leaves it to the next call.
  --- Datagrams arrive in no promised order, and one the network or a full
  --- buffer dropped never does. With `into`, a packet an earlier call
  --- returned, that table and its address are filled and returned, not
  --- new ones: a loop that reads each datagram before the next makes no
  --- tables for each.
  function receive(self, timeout_ns?: integer, into?: raw_socket.Packet): (raw_socket.Packet) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    timeout_ns = timeout_ns or self.limit
    give_way()
    local fd = self.fd
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.closed("net: the socket is closed") end
      local packet, why, errno = raw.recvfrom(fd, DATAGRAM_MAX, into)
      if packet ~= nil then return packet end
      if errno ~= raw.EAGAIN then return nil, refusal(errno, said(why, errno)) end
      local ready, waiting = waited(fd, false, timeout_ns)
      if not ready then return nil, waiting end
    end
  end

  --- Joins the multicast `group`, a numeric IPv4 or IPv6 address, on the
  --- interface `via` names (see [`cosmic.net`]; nil for the one the
  --- system chooses), so that the socket receives the datagrams sent to
  --- the group at its port. To receive them the socket is bound to the
  --- wildcard host ("0.0.0.0" or "::") or to the group itself, not to an
  --- address of the machine. A socket may join many groups, and one group
  --- on several interfaces; closing it leaves them all. Nil and a
  --- [`Failure`] where it cannot: a group that is no multicast address, one already
  --- joined there ("Address in use"), or no such interface. Raises on a
  --- `via` of the wrong form for the group's family.
  function join(self, group: string, via?: string | integer): (true) | (nil, Failure)
    checked_via(via, group:find(":", 1, true) ~= nil, 2)
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    local ok, why, errno = raw.membership(self.fd, group, via, true)
    if not ok then return nil, refusal(errno, membership_trouble(group, why, errno)) end
    return true
  end

  --- Leaves `group` on the interface `via` names, as it was given to
  --- `join`. Nil and a [`Failure`] where the socket is no member of it
  --- there.
  --- Raises as `join` does.
  function leave(self, group: string, via?: string | integer): (true) | (nil, Failure)
    checked_via(via, group:find(":", 1, true) ~= nil, 2)
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    local ok, why, errno = raw.membership(self.fd, group, via, false)
    if not ok then return nil, refusal(errno, membership_trouble(group, why, errno)) end
    return true
  end

  --- Sets how the datagrams this socket sends to a multicast group
  --- leave: each field of `opts` that is not nil, in the order `via`,
  --- `hops`, `loop`. Nil and a [`Failure`] at the first the system refuses, such
  --- as a `via` that is no interface of the machine; the ones before it
  --- stay set. Raises on a `via` of the wrong form for the family of the
  --- socket's address, and on `hops` outside 0 to 255.
  function set_multicast(self, opts: Multicast): (true) | (nil, Failure)
    local via, hops, loop = opts.via, opts.hops, opts.loop
    checked_via(via, assert(self.address.host):find(":", 1, true) ~= nil, 2)
    if hops ~= nil and (hops < 0 or hops > 255) then error("net: hops must be from 0 to 255", 2) end
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    if via ~= nil then
      local ok, why, errno = raw.multicast_interface(self.fd, via)
      if not ok then return nil, refusal(errno, "via " .. tostring(via) .. ": " .. why) end
    end
    if hops ~= nil then
      local ok, why, errno = raw.multicast_hops(self.fd, hops)
      if not ok then return nil, refusal(errno, "hops: " .. why) end
    end
    if loop ~= nil then
      local ok, why, errno = raw.multicast_loop(self.fd, loop)
      if not ok then return nil, refusal(errno, "loop: " .. why) end
    end
    return true
  end

  --- Closes the socket, ending a task's wait on it. Safe to call more
  --- than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    Poll.closing(self.fd)
    local ok, why, errno = self.socket:close()
    if not ok then return nil, refusal(errno, named(self.address) .. ": " .. why) end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Net
  --- Where a socket is, as [`Net.unix`] and [`Net.tcp`] build one: a
  --- `kind` of "unix", with the socket file's `path`, or "tcp" or "udp",
  --- with a numeric `host` and a `port`. It is the raw socket module's own
  --- record.
  type Address = raw_socket.Address

  --- A bound UDP socket, returned by [`Net.datagram`]. A class, so a
  --- `<close>` local holds one.
  type Datagram = UdpSocket

  --- One datagram a [`Datagram`]'s `receive` returns: its `data`, whole
  --- and possibly empty, and the "udp" `address` it came from.
  type Packet = raw_socket.Packet

  record DatagramOptions
    --- How long `send` and `receive` wait, in nanoseconds, from 0; nil
    --- for no limit.
    timeout_ns?: integer
    --- Lets other sockets, of this process or another, bind the same
    --- address and port, where each of them asks the same: how several
    --- programs receive one multicast group at its port. Each member
    --- gets every datagram sent to the group. A datagram sent to the
    --- port alone, not to a group, goes to one of the sockets, whichever
    --- the system picks.
    shared?: boolean
    --- That a socket of an IPv6 address takes no IPv4 datagram. Where the
    --- system says nothing else, one at "::" takes IPv4 ones too, from a
    --- mapped address (`::ffff:192.0.2.1`), and so holds its port for both
    --- families: a program with a socket for each, at one port, sets this
    --- for the IPv6 one. Nothing for an IPv4 address.
    ipv6_only?: boolean
  end

  --- How a [`Datagram`] sends to a multicast group, given to its
  --- [`set_multicast`].
  type MulticastOptions = Multicast

  --- One network interface of the machine, as [`Net.interfaces`] lists
  --- them.
  record Interface
    --- Its name: "lo", "en0".
    name: string
    --- Its index, from 1: what names it as the `via` of an IPv6 group.
    index: integer
    --- Whether it is up.
    up: boolean
    --- Whether it is a loopback interface.
    loopback: boolean
    --- Whether it carries multicast.
    multicast: boolean
    --- Its IPv4 and IPv6 addresses, numeric, a link-local IPv6 one
    --- without its zone; none for an interface that has no address. An
    --- IPv4 one names the interface as the `via` of an IPv4 group.
    addresses: {Resolved}
  end

  --- A connection, returned by `accept` and [`Net.connect`]: a
  --- [`Stream.Reader`] of what the peer sends and a [`Stream.Writer`] to
  --- it.
  type Conn = Connection.Conn

  --- The direction a [`Conn`]'s `shutdown` ends: "read", "write" or "both".
  type Shutdown = Connection.Shutdown

  --- What [`Net.connect`] takes.
  type ConnectOptions = Connection.ConnectOptions

  record ListenOptions
    --- How long `accept` waits, in nanoseconds, from 0; nil for no
    --- limit. The connections it accepts start with the same.
    timeout_ns?: integer
    --- How many connections may wait to be accepted (64 by default).
    --- A unix connection past it fails at once rather than waiting,
    --- and a TCP one waits or is reset, as the kernel has it (see
    --- [`ConnectOptions.timeout_ns`]).
    backlog?: integer
    --- A unix socket file's permission bits, from 0 to 0x1ff (0x180
    --- for 0600: its owner alone): set before the socket listens, so
    --- no connection is made before they hold. Nil keeps the umask's.
    --- Linux checks them at each connect (write permission); POSIX
    --- leaves that to the system, so a directory others cannot search
    --- is the guard that holds everywhere. In a sandbox it needs the
    --- `fattr` calls. A TCP listener ignores it.
    mode?: integer
    --- What a unix listener does where a file is at its path already
    --- (see [`Stale`]): "refuse", the default, or "replace". A TCP
    --- listener ignores it.
    stale?: Stale
    --- Each accepted TCP connection's keepalive, as
    --- [`ConnectOptions.keepalive_ns`] says: 60 seconds by default, 0
    --- for none. Set on the listener, whose connections take it. A
    --- listener [`Net.listener_from`] or [`Net.receive_listeners`] adopts
    --- shares its socket with `fd`'s holder, so the setting, the default
    --- included, is that holder's too, and every other process's that
    --- holds it (an inherited systemd socket). A unix listener ignores it.
    keepalive_ns?: integer
  end

  --- What a unix listener does with a file already at its path.
  --- "refuse" fails "Address in use". "replace" takes the name of a
  --- stale socket file, one at which a connect is refused since no
  --- server listens there: it removes that file and binds once more.
  --- The connect is a real one, which a live server accepts and sees
  --- end at once. Anything but a refused connect is taken for a live
  --- server, and fails "Address in use", as does a file that changed
  --- while it was asked; a connect the file's bits refuse fails
  --- "Permission denied", and a file that is no socket file, a symlink
  --- included, which is never followed, "Not a socket" (ENOTSOCK).
  --- Each file is left alone. Of two that replace one name at once, one
  --- listens and the other finds it there: each holds a lock (`flock`) on
  --- the directory from its look at the file until it listens, and waits
  --- up to 5 seconds, as a sleep does, for whoever has it. Without the
  --- lock two starters at once can take the name from each other, as a
  --- listener bound but not yet listening reads as stale, and one that
  --- finds its file gone fails "Address in use". The lock is not held where
  --- the directory cannot be read or locked, where another keeps it past
  --- the 5 seconds, and by a starter that does not replace. A cancel
  --- ends the wait, and so does, outside a task, a signal the innermost
  --- [`Signal.guard`] caught: the listen then fails.
  --- A process that may write the directory can put a socket file of its
  --- own at the name between the last check and the remove, and so lose it;
  --- it could remove the file any time. On macOS a connect to a server
  --- whose backlog is full is refused as well, so such a server reads as
  --- stale.
  enum Stale
    "refuse"
    "replace"
  end

  --- A socket listening at an address, returned by [`Net.listen`]. A class,
  --- so a `<close>` local holds one.
  type Listener = SocketListener

  --- What hands a server its connections: a [`Listener`], or a listener
  --- of another carrier's ([`cosmic.netstack`]'s), which
  --- [`Net.ServeSpec.listening`] takes.
  interface Acceptor
    --- Where it listens.
    address: Address
    --- The next connection, waiting as long as `timeout_ns` (nil for the
    --- acceptor's own limit); nil and a [`Failure`] where none comes, of
    --- kind "cancelled" in a cancelled task, and of kind "closed" where
    --- none will come again ([`Failure.closed`]).
    accept: function(Acceptor, timeout_ns?: integer): (Conn) | (nil, Failure)
    --- Stops listening; a wait in `accept` ends. Safe to call more than once.
    close: function(Acceptor): (true) | (nil, Failure)
  end

  --- One numeric endpoint, such as a DNS server.
  type Endpoint = ResolverConfig.Endpoint

  --- One address a name resolves to, returned by [`Net.resolve`]: its
  --- numeric form (four decimal octets for IPv4, RFC 5952's for IPv6)
  --- and its `family`, "ipv4" or "ipv6".
  type Resolved = ResolverConfig.Resolved

  record ResolveOptions
    --- How long the lookup waits in all, in nanoseconds, from 0; nil for
    --- no limit beyond the resolver's own retries.
    timeout_ns?: integer
    --- Name servers to ask in place of the system's: one or more
    --- numeric [`Net.Endpoint`]s, such as [`Net.nameservers`] lists. With
    --- them, no other resolver configuration of the system's is read.
    mut servers?: {Endpoint}
    --- A hosts file to read in place of the system's.
    mut hosts_file?: string
    --- Fail where one family's query failed (a server failure or a
    --- timeout, not "no such name" or "no address") while the other's
    --- did not, rather than return the addresses of the one that
    --- answered: for a caller that must see every address a name has.
    --- The failure's message
    --- names the family: "the IPv6 lookup: name server failed". A name the hosts file holds is answered
    --- by the file for both families.
    complete?: boolean
  end

  --- How [`Net.lookup`] asks.
  record LookupOptions
    --- How long the lookup waits in all, in nanoseconds, from 0; nil for
    --- no limit beyond the resolver's own retries.
    timeout_ns?: integer
    --- Name servers to ask in place of the system's, as
    --- [`ResolveOptions.servers`] takes them: for tests and trusted
    --- callers, never for values a sandboxed program chose.
    mut servers?: {Endpoint}
  end

  --- What [`Net.dial`] takes.
  record DialOptions
    --- How long looking the host up and connecting wait together, in
    --- nanoseconds, from 0, where `connect_ns` is nil, and then, as
    --- [`ConnectOptions.timeout_ns`], each wait of the TLS handshake and
    --- any one read or write; nil for no limit.
    timeout_ns?: integer
    --- How long looking the host up, connecting and the TLS handshake
    --- wait together, in place of `timeout_ns`, which still bounds the
    --- handshake with one address, and each wait after: for a caller with
    --- one deadline over more steps than the dial.
    connect_ns?: integer
    --- Connects over TLS as this client, once a connection is made, as
    --- [`ConnectOptions.tls`] does. Nil to connect in the clear.
    tls?: Tls.Client
    --- The name `tls` asks for and verifies the server against; nil for
    --- the host dialed, a name or an IP address.
    server_name?: string
    --- How the host is looked up, as [`Net.resolve`] takes it: its
    --- `servers` and `hosts_file`. Its `timeout_ns`, where shorter than
    --- what is left of `timeout_ns`, bounds the lookup.
    resolve?: ResolveOptions
    --- Numeric addresses to dial in place of the host's, which is then
    --- not looked up but still names the server for `tls`: an address
    --- learned elsewhere, such as a DERP map's. One or more.
    addresses?: {string}
    --- How long a connection attempt goes unanswered before the next
    --- address is tried beside it: RFC 8305's Connection Attempt Delay,
    --- 250 ms by default, from 10 ms to 2 seconds. An attempt that fails
    --- starts the next one at once.
    attempt_delay_ns?: integer
    --- Whether to connect to public addresses alone, for a host that is
    --- not trusted, such as one in a URL a user gave: each address, just
    --- before it is dialed and whether looked up or given, is held to the
    --- classes the sandbox's network relay refuses: loopback and
    --- unspecified, private, carrier-grade NAT, link-local, multicast and
    --- broadcast, cloud metadata services, documentation, benchmarking,
    --- reserved and other special ranges, every IPv6 address outside
    --- 2000::/3, and an IPv6 address that carries an IPv4 one (mapped,
    --- NAT64, 6to4). It is held to this machine's own addresses too
    --- ([`Net.interfaces`]). One refused is passed over, and
    --- the dial fails where none is left. No second lookup is made, so a
    --- name cannot show one address to the check and another to the
    --- connection. False by default.
    public_only?: boolean
  end

  --- What [`Net.serve`] serves, and how. A value out of range (no
  --- listener, an address no listener can take, a limit under 1, a
  --- timeout out of range) raises, naming the field.
  record ServeSpec
    --- Where to listen, one address or more: each is listened at, and
    --- each listener closed, by the server, which so owns every socket
    --- file it makes and removes it on stopping. Empty where `listening`
    --- gives every listener.
    listeners: {Address}
    --- Listeners already open, beside `listeners`, that the server
    --- accepts at with their own `accept` and closes on stopping: a
    --- [`cosmic.netstack`] stack's, so a protocol serves over a tunnel
    --- as over a socket. Their connections are served over TLS where
    --- `tls` is given, as `listeners`' are (`clear` is for a listener in
    --- the clear beside them), and in the clear otherwise,
    --- and count against `limits.connections`; at the
    --- limit a connection waits in its listener, `on_full` not called.
    --- Their addresses follow those of `listeners` and `clear` in what
    --- `on_ready` is given.
    listening?: {Acceptor}
    --- The protocol: run once for each connection accepted, in a task of
    --- its own, which closes the connection once it returns or raises.
    --- What it raises goes to [`Net.ServeSpec.on_error`], and the server goes
    --- on.
    serve: function(conn: Conn)
    --- What a server takes on at most.
    record Limits
      --- The most connections open at once, from 1; nil for no limit.
      --- At the limit no listener accepts: a connection that comes waits
      --- in its listener's backlog until one open closes. Past the
      --- backlog a unix one fails at once, and a TCP one waits or is
      --- reset, as the kernel has it (see [`ConnectOptions.timeout_ns`]).
      connections?: integer
    end
    --- Bounds on what the server takes on; nil for none.
    limits?: Limits
    --- Serves every connection of `listeners` over TLS, presenting
    --- these certificates: see [`cosmic.tls`]. Where they are not loaded
    --- yet, the server loads them once every listener listens, and before
    --- it accepts at `listeners` or calls `on_ready`: a connection waits in
    --- its listener's backlog meanwhile, and `clear`'s listeners serve, so
    --- a source may wait on what `clear` serves, an ACME http-01 check
    --- ([`Acme.auto`]). A source that fails fails [`Net.serve`], unless
    --- [`Tls.CertsOptions.again`] says to try again, as [`Acme.auto`]'s
    --- does where the CA did not answer: the why goes to `on_error`, and the
    --- server tries until it has them. A stop or a signal meanwhile stops
    --- the server as at any other time. It renews them in a task of its
    --- run as they come due, a failure given to `on_error` and the old ones
    --- served meanwhile. A connection's handshake happens at its first read or
    --- write, or at [`Net.Conn`]'s `handshake`, under its timeout like
    --- any read; one that fails fails that read, and every one after.
    --- With no `timeout_ns` it is done before `serve` is given the
    --- connection, within `handshake_ns`; one that fails for another
    --- reason is still given to `serve`. Nil to serve in the clear.
    tls?: Tls.Certs
    --- Where to listen in the clear beside `listeners`, which `tls`
    --- serves: port 80 for HTTP's redirect to HTTPS and ACME's http-01
    --- check. Their connections go to `serve` too, and [`Net.Conn`]'s
    --- `tls` tells them apart. Raises without `tls`, which would serve
    --- every listener in the clear.
    clear?: {Address}
    --- How each of `listeners` and `clear` is listened at: a unix
    --- socket file's `mode` and what is done with a `stale` one, the
    --- `backlog`, and `accept`'s `timeout_ns` (which only bounds each
    --- wait of the server's accepts). Nil for [`Net.listen`]'s defaults.
    listen?: ListenOptions
    --- Each connection's `timeout_ns`: how long any one wait of a read,
    --- or any one write in all, takes, from 0; nil for no limit.
    timeout_ns?: integer
    --- How long a connection's TLS handshake may take in all where
    --- `timeout_ns` is nil, from 0: 30 seconds by default. A connection
    --- whose handshake runs out is closed and never served. Where
    --- `timeout_ns` is set, it bounds each read of the handshake instead.
    handshake_ns?: integer
    --- On stopping, how long open connections have to finish, from 0,
    --- before they are closed and their tasks killed
    --- ([`Poll.Task.kill`]); nil to wait for every one. A load of `tls`
    --- under way, which the stop cancels, has as long.
    grace_ns?: integer
    --- Called once every listener listens, in a task of the server's
    --- run, with where each listens -- a port the kernel chose for one
    --- at port 0 included -- in the order of `listeners` and then of
    --- `clear`, and the server, to stop it by: once `tls` has first
    --- loaded too. A server stopped first never calls it. It may spawn
    --- tasks of its own there, which
    --- [`Net.serve`] waits for too. What it raises, [`Net.serve`] raises,
    --- having closed every listener.
    on_ready?: function(addresses: {Address}, server: Server)
    --- Called once every listener listens, with what `on_ready` is
    --- given. It runs before `tls` first loads, while a source may wait on
    --- what `clear` serves: here a caller learns the port the kernel
    --- chose for a `clear` listener at port 0, so that what checks it (a
    --- test's own ACME server) can reach it. Not called where a listener
    --- cannot be opened. What it raises, [`Net.serve`] raises, having
    --- closed every listener.
    on_listen?: function(addresses: {Address}, server: Server)
    --- Called once, before anything else: in a task of the server's
    --- run, before its signal guard is held, `tls` first loads or any
    --- listener opens. It is where a protocol readies what it serves
    --- -- opens a database, fetches what it needs -- and it may wait on
    --- [`cosmic.poll`] to do so. A [`Failure`] it returns stops
    --- [`Net.serve`] before it listens, which returns it; what it
    --- raises, [`Net.serve`] raises, as a message with its stack. A
    --- signal while it runs does what it would with no server. A task
    --- it spawns is of the run, which [`Net.serve`] waits for: it must
    --- end once the server stops (see `on_stop`).
    on_start?: function(): (true) | (nil, Failure)
    --- Called once in a task of the server's run where `on_start` did
    --- not fail, once serving has ended -- stopped, or failed before it
    --- served (a first load of `tls` that failed) -- and before the run
    --- waits for its tasks: where what `on_start` began ends (a
    --- [`cosmic.tailnet`] node's tasks), so the run can. What it raises,
    --- [`Net.serve`] raises.
    on_end?: function()
    --- Called once, as the server begins to stop -- at [`Server.stop`],
    --- or at a SIGHUP, SIGINT or SIGTERM its guard caught -- in a task of the
    --- server's run, with the server, once every listener is closed;
    --- never where the server fails or raises before it stops. It is
    --- where a protocol ends what need not finish, closing the idle
    --- connections it tracks, so a client holding one idle does not
    --- hold the drain for all of `grace_ns`, or for ever where it is
    --- nil. It is to close, not to wait: the drain, and `grace_ns`,
    --- begin once it returns, and a wait it makes holds them. A second
    --- signal cancels its wait ([`Poll.Task.cancel`]) as it ends the
    --- grace, though not the wait of a task it spawned, which
    --- [`Net.serve`] waits for too. What it raises goes to
    --- [`Net.ServeSpec.on_error`], with its stack, and the server stops all
    --- the same.
    mut on_stop?: function(server: Server)
    --- Called when the server is at `limits.connections` and a
    --- connection waits in a listener's backlog, in a task of the
    --- server's run: where a protocol closes a connection it holds idle,
    --- so that the one waiting is served once that one has closed. A
    --- listener calls it once when a connection comes to it full, and
    --- again only after a connection has closed, if it is full again
    --- with one waiting: about once for each client waiting. It is to
    --- close, not to wait. What it raises goes to
    --- [`Net.ServeSpec.on_error`], with its stack. Nil, and a connection
    --- waits until one open closes by itself.
    on_full?: function()
    --- Given what the protocol raised for a connection, with its stack,
    --- or why a listener failed to accept; nil to write each to stderr.
    --- What it raises, [`Net.serve`] raises, having closed every listener
    --- and connection, as an error in [`Poll.run`] ends it.
    on_error?: function(trouble: string)
  end

  --- A server [`Net.serve`] runs, handed to its [`Net.ServeSpec.on_ready`]
  --- and [`Net.ServeSpec.on_stop`].
  record Server
    --- Where each listener listens, as [`Net.ServeSpec.on_ready`] was given.
    addresses: {Address}
    --- Stops the server, from any task of its run: every listener is
    --- closed at once, [`Net.ServeSpec.on_stop`] is called in a task of its
    --- own, and [`Net.serve`] returns once every task of its run has
    --- ended, the connections still open after `grace_ns` closed and
    --- their tasks killed, as is a load of `tls` still under way. Stopping a server that is stopping does
    --- nothing.
    stop: function(Server)
    --- Closes every listener and connection at once, and goes on without one, as a machine does whose network is gone:
    --- a client is refused until [`resume`]. A test sees so what its program does without the server. The server's
    --- run goes on, and so do the tasks of its connections, whose reads and writes fail. It does nothing to a server that
    --- is suspended or stopping. It raises for a server with [`Net.ServeSpec.listening`], which cannot listen there
    --- again.
    suspend: function(Server)
    --- Listens again where the server listened before [`suspend`], at the same ports. Nil and a [`Failure`] where one
    --- cannot be listened at, as when another program has taken the port: the server stays suspended.
    resume: function(Server): (true) | (nil, Failure)
  end
end

local DEFAULT_BACKLOG <const> = 64

-- A second, and the longest keepalive span the kernel takes (Linux's
-- MAX_TCP_KEEPIDLE, as core/socket.h's COSMIC_KEEPALIVE_SECONDS_MAX).
local SECOND_NS <const> = Clock.seconds(1)
local KEEPALIVE_MAX_NS <const> = Clock.seconds(32767)

--- The address of the socket file at `path`.
function Net.unix(path: string): Net.Address
  return { kind = "unix", path = path }
end

--- The address of TCP `port` at `host`, a numeric IPv4 or IPv6 address.
function Net.tcp(host: string, port: integer): Net.Address
  return { kind = "tcp", host = host, port = port }
end

--- Where a [`Net.datagram`] binds or a datagram goes: UDP `port` at
--- `host`, numeric as [`Net.tcp`]'s is.
function Net.udp(host: string, port: integer): Net.Address
  return { kind = "udp", host = host, port = port }
end

--- Whether `address` reaches only this machine: a socket file, or a
--- host on the loopback, 127.0.0.0/8 or ::1, the IPv4 ones also as an
--- IPv6 listener names them (`::ffff:127.0.0.1`). A host is read as a
--- number in the spelling the system writes a peer's in, never as a name,
--- so `localhost` and `127.0.0.1.example` are not the loopback; a bare
--- host string is read as [`Net.tcp`]'s is.
function Net.loopback(address: Net.Address | string): boolean
  local host: string
  if address is string then
    host = address
  else
    if address.kind == "unix" then return true end
    host = address.host or ""
  end
  return Ip.loopback(host)
end

--- A listener and its descriptor, which [`Net.serve`] waits on itself
--- so as to take a connection only while under its limit.
local record Opened
  listener: Net.Listener
  fd: integer
end

--- The listener over `socket`, at `address`.
local function new_listener(socket: raw_socket.Socket, address: Net.Address,
                            timeout_ns: integer?): Opened
  local fd = socket:fd()
  local listener: SocketListener = {
    address = address, socket = socket, fd = fd, open = true, limit = timeout_ns }
  return { listener = listener, fd = fd }
end

--- What [`connection`] made: the socket, or, where there is none, what
--- went wrong and its errno, which `said` words. `errno` is 0 for a
--- wait's own [`Poll.TIMEOUT`], "cancelled" in a task, or
--- [`Poll.INTERRUPTED`] outside one.
local record Attempt
  socket?: raw_socket.Socket
  trouble?: string
  errno?: integer
end

--- A socket being connected in a task, closed when the task leaves it
--- unclaimed -- a run torn down while it waits included -- rather than
--- left to the collector.
local class Connecting
  --- Nil once the task has handed the socket on.
  mut socket?: raw_socket.Socket

  function __close(self)
    local socket = self.socket
    if socket ~= nil then local _, _ = socket:close() end
  end
end

--- Why `address` is no [`Net.Address`] a listener can take, or "".
local function address_trouble(address: Net.Address): string
  local kind, path, host, port = address.kind, address.path, address.host, address.port
  if kind == "unix" then
    if path ~= nil and path ~= "" then return "" end
    return "a unix address whose path is a string of at least one byte"
  end
  if kind == "tcp" then
    if host ~= nil and port ~= nil and port >= 0 and port <= 65535 then return "" end
    return "a tcp address whose host is a string and port an integer from 0 to 65535"
  end
  return "an address, from Net.unix or Net.tcp"
end

--- Why `address` is no [`Net.udp`] address, or "".
local function datagram_trouble(address: Net.Address): string
  local host, port = address.host, address.port
  if address.kind == "udp" and host is string and math.type(port) == "integer" and port ~= nil and
      port >= 0 and port <= 65535 then
    return ""
  end
  return "a udp address, from Net.udp, whose host is a string and port an integer from 0 to 65535"
end

-- The servers `listed`, false for nil, the system's; or nil and a Failure
-- where a host is no address. Raises at `level` (counted from the caller)
-- for a list no lookup takes.
local function server_list(listed: {Net.Endpoint}?, level: integer): ({Net.Endpoint} | false) | (nil, Failure)
  if listed == nil then return false end
  if #listed == 0 then
    error("net: servers must be a list of endpoints", level + 1)
  end
  local servers: mut {Net.Endpoint} = {}
  for i, endpoint in ipairs(listed) do
    local host, port, interface = endpoint.host, endpoint.port, endpoint.interface
    if port < 1 or port > 65535 then
      error("net: a server must be an endpoint with a port from 1 to 65535", level + 1)
    end
    local link_local = ResolverConfig.link_local(host)
    if interface ~= nil and not link_local then
      error("net: only a link-local (fe80::/10) server is reached on an interface", level + 1)
    end
    if link_local and (interface == nil or not ResolverConfig.interface_name(interface)) then
      error("net: a link-local server needs its interface: 1 to 15 letters, digits, '.', '-' and '_'", level + 1)
    end
    if Ip.address(host) == nil then return nil, Failure.system(raw.EINVAL) end
    servers[i] = { host = host, port = port, interface = interface }
  end
  return servers
end

--- Resolves `name` and returns every address it has, IPv4
--- and IPv6, as the system's configuration (resolv.conf and hosts),
--- or `servers` and the hosts file, makes it: none is dropped
--- or filtered, so a caller that refuses some address can refuse the
--- name. The result is every address received: where one family's
--- query fails and the other's succeeds, the result holds the one that
--- did, unless [`ResolveOptions.complete`] asks for every family or
--- none. A caller
--- that checks addresses connects only to those returned and never looks
--- the name up again. A numeric IPv4 or IPv6 address, as [`Net.tcp`]
--- takes one, resolves to itself without a query. `HOSTALIASES` is
--- ignored. A name with fewer dots than resolv.conf's ndots may be tried
--- under its `search` domains first, so a single-label name may resolve
--- under one; `LOCALDOMAIN` names others, and with neither there is none,
--- as the host's own name gives none. Each server is asked twice, whatever
--- resolv.conf's `attempts` says. On macOS that file has the servers of the
--- default resolver: one that a VPN or a file of /etc/resolver gives for
--- one domain alone (`scutil --dns` lists them) is not asked. `servers` and `hosts_file` are for tests and trusted
--- callers, never for values a sandboxed program chose. A lookup given
--- `servers` reads none of the system's resolver configuration -- no
--- resolv.conf or nsswitch.conf, no `LOCALDOMAIN` or `RES_OPTIONS` -- so it asks the name as written,
--- under no `search` domain; the hosts file is still read.
---
---     local found = assert(Net.resolve("localhost", { timeout_ns = Clock.seconds(5) }))
---     for _, resolved in ipairs(found) do print(resolved.address, resolved.family) end
---
--- Fails with "name not found" (no such name), "name has no address",
--- "name server failed" (an error or malformed response),
--- [`Poll.TIMEOUT`], "interrupted" (an open [`Signal.guard`] caught a
--- signal), or the system's words ("Connection refused" where every
--- server refuses). A `name` that is empty, over 254 bytes or holds a
--- NUL or a "%", and a `servers` list or `hosts_file` the resolver
--- refuses, fail "Invalid argument". In a task of [`Poll.run`] the call
--- waits through the run, so only that task waits for the result, and a
--- task cancelled in it ends the lookup and fails "cancelled"; anywhere
--- else it holds the thread until it returns. A `timeout_ns` out of range,
--- an empty `servers` list, a server port outside 1 to 65535, a
--- link-local server without an interface, and an `interface` that is
--- no interface name or is on any other server raise. A link-local server whose interface the host does not have,
--- or cannot name (a process held to a promises filter cannot ask), is
--- left out: with no other server the lookup fails.
--- The [`Failure`]'s kind is "timeout" for [`Poll.TIMEOUT`], "cancelled"
--- for "interrupted" and "cancelled", "system" with the errno for the
--- system's words and "Invalid argument", and else "other".
function Net.resolve(name: string, opts?: Net.ResolveOptions): ({Net.Resolved}) | (nil, Failure)
  opts = opts or {}
  Poll.checked_ns(opts.timeout_ns, "net", "timeout_ns", 2)
  local servers, refused = server_list(opts.servers, 2)
  if servers == nil then return nil, refused end
  return Resolver.addresses(name, { timeout_ns = opts.timeout_ns, servers = if servers ~= false then servers else nil end, hosts = opts.hosts_file,
    complete = opts.complete })
end

--- Looks up the records of type `record_type` that `name` has, as
--- [`Net.resolve`] looks up its addresses: through the system's resolver
--- configuration, or `servers`, in one query of the internet class.
--- Returns the records of the answer that are of that type, decoded by
--- [`cosmic.dns`]: each has the field of its type, as `srv`, `txt`, `mx`,
--- `caa` or `svcb`, or its `rdata` alone for a type [`cosmic.dns`] does not read.
--- [`Dns.ANY`] returns every record of the answer. Each record's `name`
--- is the one that holds it, so where `name` is an alias it is the name
--- the alias leads to. The records are in the order of the answer: an SRV
--- or MX caller orders them by priority and weight, or preference,
--- itself. The hosts file answers no lookup of records, and what
--- nsswitch.conf says of hosts does not matter to one.
---
---     local found = assert(Net.lookup("_imaps._tcp.example.com", Dns.SRV))
---     for _, record in ipairs(found) do
---       local srv = record.srv
---       if srv ~= nil then print(srv.target, srv.port) end
---     end
---
--- Fails as [`Net.resolve`] does, with "name has no record of that type"
--- where the name has no record of the type (or only an alias to a name
--- with none) in place of "name has no address", and "name server failed"
--- also where the response is not a DNS message [`Dns.decode`] reads. A
--- `record_type` outside 1 to 65535 raises, as do options
--- [`Net.resolve`] refuses.
function Net.lookup(name: string, record_type: integer, opts?: Net.LookupOptions): ({Dns.Record}) | (nil, Failure)
  local dns = require("cosmic.dns")
  if math.type(record_type) ~= "integer" or record_type < 1 or record_type > 65535 then
    error("net: the record type must be an integer from 1 to 65535", 2)
  end
  opts = opts or {}
  Poll.checked_ns(opts.timeout_ns, "net", "timeout_ns", 2)
  local servers, refused = server_list(opts.servers, 2)
  if servers == nil then return nil, refused end
  local message, why = Resolver.records(name, record_type, { timeout_ns = opts.timeout_ns, servers = if servers ~= false then servers else nil end })
  if message == nil then return nil, why end
  local found: mut {Dns.Record} = {}
  for _, record in ipairs(message.answers) do
    if record.class == dns.IN and (record.type == record_type or record_type == dns.ANY) then
      found[#found + 1] = record
    end
  end
  if #found == 0 then return nil, Failure.new("name has no record of that type") end
  return found
end

--- The system's DNS servers, each at port 53, as [`ResolveOptions.servers`]
--- takes them: as the system's resolver
--- configuration gives them (resolv.conf). Where none is configured the resolver's
--- default, 127.0.0.1, stands. A link-local server written with its
--- interface (`fe80::1%eth0`) comes with its [`cosmic.net.Endpoint.interface`]; one with none
--- is left out, as such a server is reached on an interface alone.
---
---     local servers = assert(Net.nameservers())
---     local found = assert(Net.resolve("localhost", { servers = servers }))
function Net.nameservers(): ({Net.Endpoint}) | (nil, Failure)
  return Resolver.nameservers()
end

--- The seconds of keepalive `ns` asks for, rounded up; nil for nil.
--- Raises at `level` where it is no integer from 0 to 32767 seconds,
--- naming `field`.
local function keepalive_seconds(ns: integer?, field: string, level: integer): integer?
  if ns == nil then return nil end
  if math.type(ns) ~= "integer" or ns < 0 or ns > KEEPALIVE_MAX_NS then
    error("net: " .. field .. " must be nil or an integer from 0 to Clock.seconds(32767)", level + 1)
  end
  return (ns + SECOND_NS - 1) // SECOND_NS
end

--- A socket connected to `address`, waiting at most `timeout_ns` through
--- [`Poll.writable`]: in a task of [`Poll.run`], through the run; anywhere
--- else, holding the thread until a signal the innermost
--- [`Signal.guard`] caught ends it.
local function connection(address: Net.Address, timeout_ns: integer?, keepalive: integer?): Attempt
  Poll.checked_ns(timeout_ns, "net", "timeout_ns", 3)
  local socket, trouble, errno = raw.start(address)
  if socket == nil then return { trouble = trouble, errno = errno } end
  local held <close>: Connecting = { socket = socket }
  if keepalive ~= nil and address.kind == "tcp" then
    local set, why, number = raw.keepalive(socket:fd(), keepalive)
    if not set then return { trouble = why, errno = number } end
  end
  local ready, why = Poll.writable(socket:fd(), timeout_ns)
  if not ready then return { trouble = why.message, errno = 0 } end
  local made, refused, number = raw.connected(socket:fd())
  if not made then return { trouble = refused, errno = number } end
  held.socket = nil
  return { socket = socket }
end

--- Which of `opts`' `mode` and `stale` is out of range, and what it
--- must be; "" and "" where neither is.
local function listen_trouble(opts: Net.ListenOptions): string, string
  local mode, stale = opts.mode, opts.stale
  if mode ~= nil and (math.type(mode) ~= "integer" or mode < 0 or mode > 0x1ff) then
    return "mode", "an integer from 0 to 0x1ff"
  end
  if stale ~= nil and stale ~= "refuse" and stale ~= "replace" then
    return "stale", "\"refuse\" or \"replace\""
  end
  return "", ""
end

--- What a unix listener's failure `errno` leaves unsaid of a file at
--- its path: whether a server answers there, or the file is no socket
--- file, and that `stale` takes a stale one's name; "" for any other.
local function taken_hint(errno: integer, replace: boolean): string
  if errno == raw.ENOTSOCK then
    return " (the file there is not a socket file: stale = \"replace\" removes only a socket file with no listening server)"
  end
  if errno ~= raw.EADDRINUSE then return "" end
  if replace then return " (a server is listening there, or the file changed during the check)" end
  return " (a file is there: stale = \"replace\" replaces a socket file with no listening server)"
end

--- How long a listener that replaces a stale socket file waits for
--- another that is at it in the same directory: far past what a bind and a
--- listen take, and short enough that a program that keeps the lock for
--- itself, as any that may read /tmp could, only delays a start.
local REPLACE_WAIT_NS <const> = Clock.seconds(5)

--- A directory's lock ([`sys.flock`]), let go as it closes.
local class DirectoryLock
  --- The directory, open; -1 where none is.
  mut fd: integer

  function __close(self)
    if self.fd >= 0 then local _, _ = sys.close(self.fd) end
  end

  --- Holds the directory of the socket file at `path` against another that
  --- would replace a file there, or not, where it cannot be locked or
  --- another keeps its lock for [`REPLACE_WAIT_NS`]. Nil and why where the
  --- wait for the lock is cancelled or, outside a task, a signal the
  --- innermost [`Signal.guard`] caught ends it.
  function hold(self, path: string): (true) | (nil, Failure)
    -- With the "/.", what is no directory is refused, not opened.
    local fd, _ = sys.open(Fs.dirname(path) .. "/.", sys.O_RDONLY)
    if fd == nil then return true end
    self.fd = fd
    local deadline = Clock.monotonic_ns() + REPLACE_WAIT_NS
    while true do
      -- Asked again and again, not waited for: the wait would hold up the
      -- other tasks of a run.
      local held, _, errno = sys.flock(fd, "exclusive", 0)
      if held then return true end
      -- In a run the signal is for the task that reads the guard, as a
      -- server's does.
      if errno == raw.EINTR and not Poll.in_task() then
        return nil, Failure.cancelled(Poll.INTERRUPTED)
      end
      if (errno ~= raw.ETIMEDOUT and errno ~= raw.EINTR) or Clock.monotonic_ns() >= deadline then
        return true
      end
      local slept, why = Clock.sleep(Clock.ms(5))
      if not slept then return nil, why end
    end
  end
end

--- What [`Net.listen`] opens, with its descriptor, or why not, with
--- the errno of the system call that failed; it raises at `level` above
--- its caller.
local function listening(address: Net.Address, opts: Net.ListenOptions,
                         level: integer): (Opened) | (nil, Failure)
  local unusable = address_trouble(address)
  if unusable ~= "" then error("net: address must be " .. unusable, level + 1) end
  local backlog = opts.backlog or DEFAULT_BACKLOG
  if backlog < 1 then error("net: backlog must be at least 1", level + 1) end
  Poll.checked_ns(opts.timeout_ns, "net", "timeout_ns", level + 1)
  local field, wanted = listen_trouble(opts)
  if field ~= "" then error("net: " .. field .. " must be " .. wanted, level + 1) end
  local keepalive = keepalive_seconds(opts.keepalive_ns, "keepalive_ns", level + 1)
  if address.kind == "tcp" and Wasm.here then
    local host = assert(address.host)
    local fd, port = Pages.listen(host, assert(address.port), backlog)
    if fd == nil then return nil, port end
    return { listener = { address = Net.tcp(host, port), socket = nil, fd = fd, open = true, limit = opts.timeout_ns }, fd = fd }
  end
  local replace = opts.stale == "replace"
  local lock <close>: DirectoryLock = { fd = -1 }
  local path = address.path
  if replace and path ~= nil then
    local held, why = lock:hold(path)
    if not held then return nil, Failure.within(why, path) end
  end
  local socket, trouble, errno = raw.listen(address, backlog, opts.mode, replace)
  if socket == nil then
    local hint = if address.kind == "unix" then taken_hint(errno, replace) else "" end
    return nil, Failure.within(refusal(errno, said(trouble, errno, address) .. hint), named(address))
  end
  if address.kind ~= "tcp" then
    return new_listener(socket, Net.unix(assert(address.path)), opts.timeout_ns)
  end
  if keepalive ~= nil then
    local set, refused, number = raw.keepalive(socket:fd(), keepalive)
    if not set then
      local _, _ = socket:close()
      return nil, Failure.within(Failure.system(number, nil, refused), named(address))
    end
  end
  local bound, why, number = raw.bound(socket:fd())
  if bound == nil then
    local _, _ = socket:close()
    return nil, Failure.within(refusal(number, why), named(address))
  end
  return new_listener(socket, Net.tcp(assert(bound.host), assert(bound.port)), opts.timeout_ns)
end

--- Listens at `address`. A unix one makes its socket file, and fails
--- where the path is already there -- a socket file left behind by a
--- listener that did not close included -- rather than take the name
--- from whatever holds it. A TCP one fails "Address in use" at a port
--- another listens at; its `address` names the port it has. In a web page
--- a TCP one listens at the loopback alone, for the other programs of the
--- page and for the page itself, and there is no unix one.
--- A unix path too long to bind whole is bound from its directory,
--- and raises where the process cannot return to its working directory
--- after. With `opts.stale` "replace", a socket file at which no server
--- listens is removed first, which may wait for another starter (see
--- [`Net.Stale`]); with `opts.mode`, the
--- file's permission bits are set before it listens.
--- A failure a system call returned keeps its errno, which
--- [`sys.errno_name`] names: EADDRNOTAVAIL for an address no interface
--- has, EAFNOSUPPORT for IPv6 where the kernel has it off. An `address`
--- that is no [`Net.Address`] (a unix one with an empty path, a TCP
--- port past 65535) raises, as do a `backlog` below 1, a `mode` past
--- 0x1ff and a `stale` that is no [`Net.Stale`].
function Net.listen(address: Net.Address, opts?: Net.ListenOptions): (Net.Listener) | (nil, Failure)
  local opened, why = listening(address, opts or {}, 2)
  if opened == nil then return nil, why end
  return opened.listener
end

--- Binds a UDP socket at `address`, a [`Net.udp`] one: port 0 takes a
--- port the kernel chooses, which the socket's `address` then names, and
--- the host "0.0.0.0" or "::" takes datagrams at every address of the
--- machine. Nil and a Failure where it cannot be bound: a port in use, or a
--- host that is no numeric address. With `shared`, a port in use by
--- sockets that are all `shared` is bound all the same
--- ([`DatagramOptions.shared`]). Raises on an address of another
--- kind or with a port past 65535, and on a `timeout_ns` no wait can last.
function Net.datagram(address: Net.Address, opts?: Net.DatagramOptions): (Net.Datagram) | (nil, Failure)
  local trouble = datagram_trouble(address)
  if trouble ~= "" then error("net: address must be " .. trouble, 2) end
  local timeout_ns = if opts ~= nil then opts.timeout_ns else nil end
  Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
  local socket, why, errno = raw.datagram(address, opts ~= nil and opts.shared == true,
    opts ~= nil and opts.ipv6_only == true)
  if socket == nil then
    return nil, Failure.within(refusal(errno, said(why, errno, address)), named(address))
  end
  local fd = socket:fd()
  local bound, unbound, number = raw.bound(fd)
  if bound == nil then
    local _, _ = socket:close()
    return nil, Failure.within(refusal(number, unbound), named(address))
  end
  local made: UdpSocket = { address = bound, socket = socket, fd = fd, open = true, limit = timeout_ns }
  return made
end

--- The machine's network interfaces, each once with every IPv4 and IPv6
--- address it has, in the system's order: what a caller picks the `via`
--- of a multicast call from. An interface with no address is listed with
--- none. Nil and a Failure where the system does not say. On Linux it is asked
--- over a netlink socket, which a sandbox ([`cosmic.sandbox`]) allows only
--- where it allows IPv4 and IPv6 sockets, so the call fails in one that
--- has none. A sandbox that has them is in a network namespace of its
--- own, and lists that namespace's interfaces, not the machine's.
function Net.interfaces(): ({Net.Interface}) | (nil, Failure)
  local entries, why, errno = raw.interfaces()
  if entries == nil then return nil, Failure.within(refusal(errno, why), "net: interfaces") end
  local listed: mut {Net.Interface} = {}
  local by_name: mut {string: mut {Net.Resolved}} = {}
  for _, entry in ipairs(entries) do
    local known = by_name[entry.name]
    local addresses: mut {Net.Resolved} = known or {}
    if known == nil then
      by_name[entry.name] = addresses
      listed[#listed + 1] = {
        name = entry.name, index = entry.index, up = entry.up, loopback = entry.loopback,
        multicast = entry.multicast, addresses = addresses,
      }
    end
    local address, family = entry.address, entry.family
    if address ~= nil and family ~= nil then
      addresses[#addresses + 1] = { address = address, family = family }
    end
  end
  return listed
end

--- The listener over a listening TCP socket this process already holds:
--- one it inherited, or one received over a Unix socket with
--- `sendfds`/`recvfds`. It takes a copy of `fd`, so closing the listener
--- never closes `fd`, which stays its holder's to close, and the
--- listener then behaves as one [`Net.listen`] returned: its `address` is
--- the socket's own, and `accept`, [`set_timeout`] and `close` are the same.
--- The copy shares `fd`'s open file description, so adopting makes `fd`
--- nonblocking, as every listener here is, for whoever else holds it.
--- Anything but a listening stream socket of IPv4 or IPv6 -- a file, a
--- pipe, a datagram or unconnected socket, a unix listener -- fails nil
--- and a Failure, naming `fd`. A descriptor the runtime retains raises, as it does
--- anywhere; so does an `fd` that is no integer from 0, or a
--- `timeout_ns` no wait can last.
function Net.listener_from(fd: integer, opts?: Net.ListenOptions): (Net.Listener) | (nil, Failure)
  if math.type(fd) ~= "integer" or fd < 0 then
    error("net: fd must be an integer from 0", 2)
  end
  Poll.checked_ns(if opts ~= nil then opts.timeout_ns else nil end, "net", "timeout_ns", 2)
  local keepalive = keepalive_seconds(if opts ~= nil then opts.keepalive_ns else nil end, "keepalive_ns", 2)
  local socket, why, errno = raw.adopt(fd)
  if socket == nil then
    local reason = why
    if errno == raw.EINVAL then reason = "it is not listening" end
    return nil, Failure.within(refusal(errno, reason), "net: descriptor " .. tostring(fd) .. " is not a listening TCP socket")
  end
  if keepalive ~= nil then
    local set, refused, number = raw.keepalive(socket:fd(), keepalive)
    if not set then
      local _, _ = socket:close()
      return nil, Failure.within(refusal(number, refused), "net: descriptor " .. tostring(fd))
    end
  end
  local bound, unbound, number = raw.bound(socket:fd())
  if bound == nil then
    local _, _ = socket:close()
    return nil, Failure.within(refusal(number, unbound), "net: descriptor " .. tostring(fd))
  end
  return new_listener(socket, Net.tcp(assert(bound.host), assert(bound.port)),
    if opts ~= nil then opts.timeout_ns else nil end).listener
end

--- The two listeners a sandbox's relay channel carries: the TCP sockets a
--- child bound in a network namespace of its own and sent over `channel`,
--- a descriptor this process holds, in the order they were sent. Each is
--- adopted as [`Net.listener_from`] does, and the descriptors received
--- are closed. A channel that carries no such pair, or sockets that are no
--- listening TCP, fails nil and a Failure; `channel` is left open for its holder
--- to close. The child sends both in one message before it runs its
--- program, so a channel whose start has returned holds them already and
--- this does not wait; a `timeout_ns` no wait can last raises.
---
--- `channel` is the descriptor of the channel's receiving end. `opts`
--- are the listeners' options. Returns the listeners, or nil and why
--- there are none.
function Net.receive_listeners(channel: integer, opts?: Net.ListenOptions): ({Net.Listener}) | (nil, Failure)
  if math.type(channel) ~= "integer" or channel < 0 then
    error("net: channel must be an integer from 0", 2)
  end
  Poll.checked_ns(if opts ~= nil then opts.timeout_ns else nil end, "net", "timeout_ns", 2)
  local _ = keepalive_seconds(if opts ~= nil then opts.keepalive_ns else nil end, "keepalive_ns", 2)
  local received, why, errno = raw.recvfds(channel, 2)
  if received == nil then
    return nil, Failure.within(refusal(errno, why), "net: descriptor " .. tostring(channel))
  end
  local listeners: mut {Net.Listener} = {}
  local failure: Failure? = nil
  for _, owned in ipairs(received) do
    if failure == nil then
      local listener, trouble = Net.listener_from(owned:fd(), opts)
      if listener == nil then
        failure = trouble
      else
        listeners[#listeners + 1] = listener
      end
    end
    local _, _ = owned:close()
  end
  if failure ~= nil then
    for _, listener in ipairs(listeners) do
      local _, _ = listener:close()
    end
    return nil, failure
  end
  return listeners
end

--- A connection in its handshake, closed however that ends but by
--- [`Securing.done`].
local class Securing
  mut conn?: Net.Conn

  --- The handshake ended well: the connection is the caller's.
  function done(self) self.conn = nil end

  function __close(self)
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:close() end
  end
end

-- Net.connect, a frame below it.
local function connecting(address: Net.Address, opts?: Net.ConnectOptions): (Net.Conn) | (nil, Failure)
  local unusable = address_trouble(address)
  if unusable ~= "" then error("net: address must be " .. unusable, 3) end
  local timeout_ns = if opts ~= nil then opts.timeout_ns else nil end
  if opts ~= nil and opts.server_name ~= nil and opts.tls == nil then
    error("net: opts.server_name requires opts.tls", 3)
  end
  local keepalive = keepalive_seconds(if opts ~= nil then opts.keepalive_ns else nil end, "opts.keepalive_ns", 3)
  local conn: Net.Conn
  if Wasm.here then
    local made, why = Pages.connect((if address.kind == "unix" then "unix:" else "tcp:" end) .. named(address), timeout_ns, timeout_ns)
    if made == nil then return nil, why end
    conn = made
  else
    local attempt = connection(address, timeout_ns, keepalive)
    local socket = attempt.socket
    if socket == nil then
      local errno = assert(attempt.errno)
      return nil, Failure.within(refusal(errno, said(assert(attempt.trouble), errno, address)), named(address))
    end
    conn = Connection.new(socket, timeout_ns, true)
  end
  local client = if opts ~= nil then opts.tls else nil end
  if client == nil then return conn end
  local name = (opts and opts.server_name) or address.host
  local securing <close>: Securing = { conn = conn }
  local secured, why = conn:start_tls(client, name)
  if not secured then return nil, Failure.within(why, named(address)) end
  securing:done()
  return conn
end

--- Connects to `address`. A unix one fails "No such file or directory"
--- where there is no socket file and "Connection refused" where nothing
--- listens at it, and fails at once at a listener whose backlog is
--- full (see [`ConnectOptions.timeout_ns`]). A TCP one waits
--- for the connection to be made, and fails "Connection refused" where
--- nothing listens at the port. At a TCP listener whose backlog is full
--- it waits or, where the kernel replies to it, is reset, as it is made or
--- just after (see [`ConnectOptions.timeout_ns`]).
--- A unix path too long to connect to whole is connected to from its
--- directory, and raises where the process cannot return to its working
--- directory after. An `address` that is no [`Net.Address`] raises.
--- With `opts.tls` the connection is returned once its TLS handshake is
--- done and the server verified; one that fails is closed, and its why
--- returned. The failure keeps the errno of the system call that refused
--- the connection ([`sys.ECONNREFUSED`]) or broke it in the handshake,
--- and is of kind "timeout" once `opts.timeout_ns` passes, or the
--- system's own time to connect does ([`sys.ETIMEDOUT`]).
---
--- In a program that runs in a web page the page makes the connection:
--- a unix path leads to what the page offers there. The TLS is still
--- this program's.
---
---     local client = assert(Tls.client())
---     local conn = assert(Net.connect(Net.tcp("93.184.215.14", 443),
---       { tls = client, server_name = "example.com", timeout_ns = Clock.seconds(10) }))
function Net.connect(address: Net.Address, opts?: Net.ConnectOptions): (Net.Conn) | (nil, Failure)
  local conn, why = connecting(address, opts)
  if conn == nil then return nil, why end
  return conn
end

--- RFC 8305's Connection Attempt Delay, and the bounds it recommends.
local ATTEMPT_DELAY_NS <const> = Clock.ms(250)
local ATTEMPT_DELAY_LEAST_NS <const> = Clock.ms(10)
local ATTEMPT_DELAY_MOST_NS <const> = Clock.seconds(2)

--- RFC 8305's Resolution Delay: how long IPv4 addresses wait for the
--- IPv6 ones a lookup still asks for.
local RESOLUTION_DELAY_NS <const> = Clock.ms(50)

--- How many attempts one dial keeps waiting at once, so that a name with
--- many addresses that do not answer holds no more descriptors: with that
--- many waiting, the next starts once the oldest has had
--- [`ATTEMPT_LEAST_NS`], and takes its place.
local ATTEMPTS_MOST <const> = 8

--- How long an attempt waits at least before another takes its place:
--- past the second after which a SYN that was lost is sent again.
local ATTEMPT_LEAST_NS <const> = Clock.seconds(2)

--- The addresses a dial has yet to try, taken in the order RFC 8305
--- (section 4) dials them: the families in turn, each family's addresses
--- in the order given, so that a family that does not answer costs one
--- attempt delay rather than a timeout.
local class Untried
  four: mut {string}
  six: mut {string}
  --- Whether the next is to be an IPv6 one, where any is left.
  mut six_next: boolean
  --- How many were taken.
  mut taken: integer
  --- The lookup that may find more, nil once it has ended.
  mut asking?: Resolver.Lookup
  --- When the IPv4 addresses go without the IPv6 ones, which are still
  --- asked for: 0 for no wait.
  mut four_at: integer
  --- Why an address is not dialed, "" where it may be; nil where any may.
  mut barred?: function(address: string): string

  function __close(self)
    local asking = self.asking
    self.asking = nil
    if asking ~= nil then asking:__close() end
  end

  --- How many are left.
  function count(self): integer
    return #self.four + #self.six
  end

  --- Adds what the lookup has found since, and is done with it once it
  --- has ended.
  function learn(self)
    local asking = self.asking
    if asking == nil then return end
    for _, found in ipairs(asking:take()) do
      local list = if found.family == "ipv6" then self.six else self.four end
      list[#list + 1] = found.address
    end
    if asking:done() or #self.six > 0 or self.taken > 0 then
      self.four_at = 0
    elseif #self.four > 0 and self.four_at == 0 then
      self.four_at = Clock.monotonic_ns() + RESOLUTION_DELAY_NS
    end
    if asking:done() then self.asking = nil end
  end

  --- Takes the next.
  function take(self): string
    local six = if self.six_next then #self.six > 0 else #self.four == 0 end
    self.six_next = not six
    self.taken = self.taken + 1
    return (assert(table.remove(if six then self.six else self.four end, 1), "net: no address is left to try"))
  end

  --- Puts `addresses`, none of them known to fail, before the rest, the
  --- first one's family next.
  function restore(self, addresses: {string})
    local first = addresses[1]
    if first == nil then return end
    self.six_next = first:find(":", 1, true) ~= nil
    for i = #addresses, 1, -1 do
      local address = Array.at(addresses, i)
      table.insert(if address:find(":", 1, true) ~= nil then self.six else self.four end, 1, address)
    end
  end
end

--- `addresses`, none of them tried, the first one's family first.
local function untried(addresses: {string}): Untried
  local all: Untried = { four = {}, six = {}, six_next = false, taken = 0, asking = nil, four_at = 0, barred = nil }
  all:restore(addresses)
  return all
end

--- The sockets a race is connecting, closed as it ends but for the one
--- it handed on, each with its host and its place in the order tried.
local class Racing
  sockets: mut {raw_socket.Socket}
  hosts: mut {string}
  places: mut {integer}
  --- When each started.
  began: mut {integer}

  function __close(self)
    for _, socket in ipairs(self.sockets) do
      local _, _ = socket:close()
    end
  end
end

--- What a race to connect made: a socket, or nil where it made none.
local record Raced
  socket?: raw_socket.Socket
  --- The address `socket` reached.
  host?: string
  --- Why there is no socket; with one, why the other addresses that
  --- failed did, "" where none did, or none was left to try.
  trouble: string
  --- The kind of the last failure, where there is no socket.
  kind?: Failure.Kind
  --- The errno of the last address that failed, 0 where no system call
  --- refused it or the lookup failed; with a kind of neither "timeout"
  --- nor "cancelled" alone.
  errno?: integer
end

--- `why`, a lookup's failure, as a dial says it: with no errno, which
--- would read as the answer of the host, which nothing reached. That of a
--- system call is of the name server, and its words do not end as a
--- refusal by the host does; EINVAL is of what the lookup was given, such as
--- a `host` that is no name, and ENOMEM of this process.
local function unasked(why: Failure): Failure
  if why.errno == 0 then return why end
  if why.errno == raw.EINVAL or why.errno == sys.ENOMEM then return Failure.new(why.message) end
  return Failure.new("the name server could not be queried (" .. why.message .. ")")
end

--- Connects to `port` at each address `left` gives, the next started once
--- `delay_ns` passes with no attempt made or as one fails, at most
--- [`ATTEMPTS_MOST`] of them waited on together until one is made -- RFC
--- 8305's Happy Eyeballs -- or `deadline` (a monotonic time, nil for
--- none) passes. The addresses the lookup of `left` finds meanwhile are
--- raced too. The others are closed, and those a win cut short put
--- back in `left`. Where several are made in one wait, the first started
--- wins.
local function race(left: Untried, port: integer, deadline: integer?, delay_ns: integer): Raced
  -- An answer that came while the caller secured a connection is read
  -- before the lookup's timers run.
  local before = left.asking
  if before ~= nil and #before.fds > 0 then
    local had, why = Poll.wait_any(before.fds, before.events, 0)
    if had ~= nil then
      before:step(before.fds, had)
    elseif why.kind ~= "timeout" then
      return { trouble = why.message, kind = why.kind }
    end
  end
  local racing <close>: Racing = { sockets = {}, hosts = {}, places = {}, began = {} }
  -- Why each attempt failed, by its place in the order tried.
  local failed: mut {integer: string} = {}
  -- The errno of each that a system call refused.
  local errnos: mut {integer: integer} = {}
  local tried = 0
  local next_at = Clock.monotonic_ns()
  local function lost(): string
    local words: mut {string} = {}
    for place = 1, tried do
      local why = failed[place]
      if why ~= nil then words[#words + 1] = why end
    end
    return table.concat(words, "; ")
  end
  local function all_failed(): Raced
    return { trouble = lost(), kind = "other", errno = errnos[tried] or 0 }
  end
  local function timed_out(): Raced
    local text = Poll.TIMEOUT
    local so_far = lost()
    if so_far ~= "" then text = text .. " (" .. so_far .. ")" end
    return { trouble = text, kind = "timeout" }
  end
  -- What the last wait found of the lookup's descriptors.
  local asked_fds, asked_events: {integer}?, {integer}?
  while true do
    local asking = left.asking
    if asking ~= nil then
      asking:step(asked_fds, asked_events)
      asked_fds, asked_events = nil, nil
      left:learn()
      local unfound = asking.trouble
      if unfound ~= nil and left.asking == nil and left.taken == 0 and left:count() == 0 then
        local why = unasked(unfound)
        return { trouble = why.message, kind = why.kind }
      end
    end
    -- Where every address has failed that is the reason, however late, and
    -- whether or not the lookup has ended.
    if left.asking == nil and left:count() == 0 and #racing.sockets == 0 then
      return all_failed()
    end
    local now = Clock.monotonic_ns()
    if deadline ~= nil and now >= deadline then
      if left.taken > 0 and left:count() == 0 and #racing.sockets == 0 then
        return all_failed()
      end
      return timed_out()
    end
    local due = math.max(next_at, left.four_at)
    if #racing.sockets >= ATTEMPTS_MOST then
      due = math.max(due, Array.at(racing.began, 1) + ATTEMPT_LEAST_NS)
    end
    if left:count() > 0 and now >= left.four_at and (now >= due or #racing.sockets == 0) then
      local host = left:take()
      tried = tried + 1
      local place = tried
      local address = Net.tcp(host, port)
      local barred = left.barred
      local bar = if barred ~= nil then barred(host) else "" end
      if bar ~= "" then
        -- Nothing is started, and the loop takes the next at once.
        failed[place] = host .. " is " .. bar .. " (refused by public_only)"
        continue
      end
      local socket, trouble, errno = raw.start(address)
      if socket == nil then
        local why = host .. ": " .. said(trouble, errno, address)
        failed[place], errnos[place] = why, errno
      else
        racing.sockets[#racing.sockets + 1] = socket
        racing.hosts[#racing.hosts + 1] = host
        racing.places[#racing.places + 1] = place
        racing.began[#racing.began + 1] = now
        if #racing.sockets > ATTEMPTS_MOST then
          local oldest = assert(table.remove(racing.sockets, 1))
          failed[assert(table.remove(racing.places, 1))] = assert(table.remove(racing.hosts, 1)) .. ": " .. Poll.TIMEOUT
          table.remove(racing.began, 1)
          local _, _ = oldest:close()
        end
        next_at = now + delay_ns
      end
    else
      local wait: integer? = nil
      if deadline ~= nil then wait = math.max(deadline - now, 0) end
      if left:count() > 0 then
        local until_next = math.max(due - now, 0)
        wait = if wait == nil then until_next else math.min(wait, until_next) end
      end
      local fds, masks: mut {integer}, mut {integer} = {}, {}
      for _, socket in ipairs(racing.sockets) do
        fds[#fds + 1], masks[#masks + 1] = socket:fd(), sys.POLLOUT
      end
      local ongoing = left.asking
      if ongoing ~= nil then
        wait = if wait == nil then ongoing.wait_ns else math.min(wait, ongoing.wait_ns) end
        for i, fd in ipairs(ongoing.fds) do
          fds[#fds + 1], masks[#masks + 1] = fd, Array.at(ongoing.events, i)
        end
      end
      local had, why = Poll.wait_any(fds, masks, wait)
      if had == nil then
        -- A wait that ran out with time left was the attempt delay's;
        -- the loop starts the next attempt or finds the deadline passed.
        if why.kind ~= "timeout" then return { trouble = why.message, kind = why.kind } end
      else
        -- The first started that was made wins; every one that failed is
        -- settled, last first, so a removal leaves the places before it.
        local won = 0
        if ongoing ~= nil then
          local events: mut {integer} = {}
          for i = 1, #ongoing.fds do
            events[#events + 1] = Array.at(had, #racing.sockets + i)
          end
          asked_fds, asked_events = ongoing.fds, events
        end
        for place = #racing.sockets, 1, -1 do
          if Array.at(had, place) ~= 0 then
            local socket = Array.at(racing.sockets, place)
            local made, refused, number = raw.connected(socket:fd())
            if not made then
              local host = Array.at(racing.hosts, place)
              local trouble = host .. ": " .. said(refused, number, Net.tcp(host, port))
              failed[Array.at(racing.places, place)] = trouble
              errnos[Array.at(racing.places, place)] = number
              table.remove(racing.sockets, place)
              table.remove(racing.hosts, place)
              table.remove(racing.places, place)
              table.remove(racing.began, place)
              if won > place then won = won - 1 end
              local _, _ = socket:close()
              next_at = Clock.monotonic_ns()
            else
              won = place
            end
          end
        end
        if won > 0 then
          local socket = assert(table.remove(racing.sockets, won))
          local host = assert(table.remove(racing.hosts, won))
          left:restore(racing.hosts)
          return { socket = socket, host = host, trouble = lost() }
        end
      end
    end
  end
end

--- Why `opts` holds a value [`Net.dial`] cannot take, naming the field,
--- or "".
local function dial_trouble(host: string, port: integer, opts: Net.DialOptions): string
  if not (host is string and host ~= "") then
    return "host must be a name or a numeric address, a string of at least one byte"
  end
  if not (math.type(port) == "integer" and port >= 1 and port <= 65535) then
    return "port must be an integer from 1 to 65535"
  end
  local delay = opts.attempt_delay_ns
  if delay ~= nil and (math.type(delay) ~= "integer" or delay < ATTEMPT_DELAY_LEAST_NS or
      delay > ATTEMPT_DELAY_MOST_NS) then
    return "opts.attempt_delay_ns must be nil or an integer from Clock.ms(10) to Clock.seconds(2)"
  end
  -- One of another type would leave the check out, unseen.
  if opts.public_only ~= nil and type(opts.public_only) ~= "boolean" then
    return "opts.public_only must be a boolean"
  end
  local addresses = opts.addresses
  if addresses ~= nil then
    if #addresses == 0 then return "opts.addresses must be nil or a list of one address or more" end
    for i, address in ipairs(addresses) do
      if not (address is string and Ip.address(address) ~= nil) then
        return "opts.addresses[" .. tostring(i) .. "] must be a numeric IPv4 or IPv6 address"
      end
    end
  end
  return ""
end

--- The addresses [`Net.dial`] races for `host`: those `opts` gives, or
--- those a lookup of `budget` nanoseconds at most finds, and goes on to
--- find. Nil and why where `opts` asks for a complete lookup, which is
--- waited for, and it fails.
local function targets(host: string, opts: Net.DialOptions, budget: integer?): (Untried) | (nil, Failure)
  local given = opts.addresses
  if given ~= nil then return untried(given) end
  local asked = opts.resolve or {}
  local lookup_ns = budget
  local own = asked.timeout_ns
  Poll.checked_ns(own, "net", "opts.resolve.timeout_ns", 3)
  if own ~= nil and (lookup_ns == nil or own < lookup_ns) then lookup_ns = own end
  local servers = server_list(asked.servers, 3)
  if servers == nil then
    return nil, Failure.new("the host of a server in opts.resolve.servers is not an IP address")
  end
  if asked.complete == true then
    local found, why = Net.resolve(host, {
      timeout_ns = lookup_ns, servers = asked.servers, hosts_file = asked.hosts_file, complete = true })
    if found == nil then return nil, why end
    local listed: mut {string} = {}
    for _, resolved in ipairs(found) do
      listed[#listed + 1] = resolved.address
    end
    local all = untried(listed)
    all.six_next = true
    return all
  end
  return {
    four = {}, six = {}, six_next = true, taken = 0, four_at = 0, barred = nil,
    asking = Resolver.start(host, { timeout_ns = lookup_ns, servers = if servers ~= false then servers else nil end, hosts = asked.hosts_file }),
  }
end

--- Says why an address is no public one, "" for one that is: by the
--- classes the sandbox's relay refuses, and this machine's addresses.
local function public_alone(): (function(address: string): string) | (nil, Failure)
  local found, why = Net.interfaces()
  if found == nil then
    return nil, Failure.within(why, "public_only cannot list this machine's addresses")
  end
  local addresses: mut {string} = {}
  for _, interface in ipairs(found) do
    for _, resolved in ipairs(interface.addresses) do
      -- A loopback address has a class, which says more.
      if not Ip.loopback(resolved.address) then addresses[#addresses + 1] = resolved.address end
    end
  end
  -- Loaded here, so that no other dial loads it.
  local Address = require("cosmic.relay.address")
  local own = Address.own_addresses(addresses)
  return function(address: string): string return Address.refused(address, own) end
end

--- [`Net.dial`], its failure.
local function dialing(host: string, port: integer, opts: Net.DialOptions): (Net.Conn) | (nil, Failure)
  local timeout_ns = opts.timeout_ns
  local budget = opts.connect_ns or timeout_ns
  local deadline = Clock.deadline(budget)
  local where = Ip.authority(host, port)
  local found, unfound = targets(host, opts, budget)
  if found == nil then
    return nil, Failure.within(unasked(unfound), where)
  end
  local left <close> = found
  if opts.public_only == true then
    local barred, unlisted = public_alone()
    if barred == nil then return nil, Failure.within(unlisted, where) end
    left.barred = barred
  end
  local client = opts.tls
  -- Why the addresses tried failed.
  local lost: mut {string} = {}
  -- The failure of the last handshake, the dial's where no address is
  -- left after it.
  local unsecured: Failure? = nil
  while true do
    local raced = race(left, port, deadline, opts.attempt_delay_ns or ATTEMPT_DELAY_NS)
    local socket = raced.socket
    if socket == nil then
      if raced.trouble == "" and unsecured ~= nil then return nil, unsecured end
      lost[#lost + 1] = raced.trouble
      local text = where .. ": " .. table.concat(lost, "; ")
      if raced.kind == "timeout" then return nil, Failure.timeout(text) end
      if raced.kind == "cancelled" then return nil, Failure.cancelled(text) end
      return nil, refusal(raced.errno or 0, text)
    end
    local conn = Connection.new(socket, timeout_ns, true)
    if client == nil then return conn end
    local securing <close>: Securing = { conn = conn }
    if opts.connect_ns ~= nil then
      local limit = Clock.left(deadline)
      if limit ~= nil and (timeout_ns == nil or limit < timeout_ns) then conn:set_timeout(limit) end
    end
    local secured, why = conn:start_tls(client, opts.server_name or host)
    if secured then
      conn:set_timeout(timeout_ns)
      securing:done()
      return conn
    end
    local unanswered = conn.unanswered
    if raced.trouble ~= "" then lost[#lost + 1] = raced.trouble end
    local reached = assert(raced.host)
    local context = where
    if left.taken > 1 or left:count() > 0 then
      local before = if #lost > 0 then table.concat(lost, "; ") .. "; " else "" end
      context = where .. ": " .. before .. reached
    end
    unsecured = Failure.within(why, context)
    -- What a peer said of itself, a certificate that does not verify
    -- above all, is the host's answer, and no other address is asked for a
    -- better one.
    if not unanswered or (left:count() == 0 and left.asking == nil) or Clock.left(deadline) == 0 then
      return nil, unsecured
    end
    lost[#lost + 1] = reached .. ": " .. why.message
  end
end

--- [`Net.dial`] in a program that runs in a web page, which looks names up itself.
local function dialing_in_page(host: string, port: integer, opts: Net.DialOptions): (Net.Conn) | (nil, Failure)
  if opts.public_only == true then
    return nil, Failure.new(Ip.authority(host, port) .. ": opts.public_only does not work in a web page, which resolves names itself")
  end
  local timeout_ns = opts.timeout_ns
  local limit = opts.connect_ns or timeout_ns
  local deadline = if limit ~= nil then Clock.monotonic_ns() + limit else nil end
  local conn: Net.Conn? = nil
  local lost: Failure? = nil
  for _, address in ipairs(opts.addresses or { host }) do
    local made, why = Pages.connect("tcp:" .. Ip.authority(address, port), Clock.left(deadline), timeout_ns)
    if made ~= nil then
      conn = made
      break
    end
    lost = why
    -- The page may ask the person about each, so none is asked for in vain.
    if why.kind == "cancelled" or Clock.left(deadline) == 0 then break end
  end
  if conn == nil then return nil, lost! end
  local client = opts.tls
  if client == nil then return conn end
  local securing <close>: Securing = { conn = conn }
  if opts.connect_ns ~= nil then
    local left = Clock.left(deadline)
    if left ~= nil and (timeout_ns == nil or left < timeout_ns) then conn:set_timeout(left) end
  end
  local secured, why = conn:start_tls(client, opts.server_name or host)
  if not secured then return nil, Failure.within(why, Ip.authority(host, port)) end
  securing:done()
  conn:set_timeout(timeout_ns)
  return conn
end

--- Connects to TCP `port` at `host`, a name or a numeric address, as
--- RFC 8305's Happy Eyeballs does: the name is looked up
--- ([`Net.resolve`]), its addresses ordered IPv6 and IPv4 in turn (those
--- of `opts.addresses` from the first one's family), and each started 250 ms
--- ([`DialOptions.attempt_delay_ns`]) after the last or as soon as the
--- last fails, those left waiting raced until one is made and the rest
--- closed. So a host whose IPv6 is broken, or a first address that does
--- not answer, costs one attempt delay, not a whole timeout. At most 8
--- wait at once: past that, the next address waits until the oldest has
--- had 2 seconds, and takes its place.
--- With `opts.tls` the connection that won is secured, as
--- [`Net.connect`]'s is, against `opts.server_name` or `host`. Where the
--- server closes or resets it in the handshake, or `opts.timeout_ns`
--- ends the handshake, and the time to connect (`opts.connect_ns`, or
--- else `opts.timeout_ns`) is not over, the addresses not yet known to
--- fail are raced in turn; a handshake that fails in any
--- other way, a certificate that does not verify above all, ends the
--- dial. The race starts before the lookup ends:
--- with the first IPv6 address, or 50 ms after the IPv4 ones where the
--- IPv6 lookup is not done (RFC 8305's Resolution Delay), and what it
--- finds after joins in. A name asked under search domains first, and a
--- lookup [`ResolveOptions.complete`], are waited for whole.
---
--- It fails with a [`Failure`] whose message starts with `host:port`:
--- of kind "timeout" once `opts.timeout_ns` or `opts.connect_ns` passes, "cancelled" in a
--- cancelled task or, outside a task, once the innermost
--- [`Signal.guard`] catches a signal ("interrupted"), and otherwise
--- naming why each address failed, in the order they were tried, its
--- errno the last one's ([`sys.ECONNREFUSED`]; [`sys.ETIMEDOUT`], of kind
--- "timeout" too where it was connecting; 0 where no system call
--- refused that one or broke its handshake, and where
--- the lookup failed, which reached no address). A
--- `host` that is no string or empty, a port out of 1 to 65535, an
--- `attempt_delay_ns` out of range or an address in `opts.addresses`
--- that is not numeric raises.
---
--- A program that runs in a web page has the page make the connection: the
--- page looks `host` up, tries `opts.addresses` one after the other, and
--- `opts.resolve` is not read. The TLS is still this program's. With
--- `opts.public_only` it fails there, as the page says no address.
---
---     local conn = assert(Net.dial("example.com", 443,
---       { tls = assert(Tls.client()), timeout_ns = Clock.seconds(10) }))
function Net.dial(host: string, port: integer, opts?: Net.DialOptions): (Net.Conn) | (nil, Failure)
  local o = opts or {}
  local trouble = dial_trouble(host, port, o)
  if trouble ~= "" then error("net: " .. trouble, 2) end
  Poll.checked_ns(o.timeout_ns, "net", "opts.timeout_ns", 2)
  Poll.checked_ns(o.connect_ns, "net", "opts.connect_ns", 2)
  if o.server_name ~= nil and o.tls == nil then
    error("net: opts.server_name requires opts.tls", 2)
  end
  if Wasm.here then return dialing_in_page(host, port, o) end
  return dialing(host, port, o)
end

--- Raises for the spec's `field`, at the caller of [`Net.serve`].
local function spec_error(field: string, wanted: string): never
  error("net: spec." .. field .. " must be " .. wanted, 4)
end

--- Raises, naming the field, where `spec` holds a value the server cannot take.
local function checked_spec(spec: Net.ServeSpec)
  local listeners = spec.listeners
  if #listeners == 0 and #(spec.listening or {}) == 0 then
    spec_error("listeners", "a list of at least one address when `listening` is empty")
  end
  for i, address in ipairs(listeners) do
    local trouble = address_trouble(address)
    if trouble ~= "" then spec_error("listeners[" .. tostring(i) .. "]", trouble) end
  end
  local clear = spec.clear
  if clear ~= nil then
    if spec.tls == nil then
      spec_error("clear", "nil when there is no tls, because every listener is already in the clear")
    end
    for i, address in ipairs(clear) do
      local trouble = address_trouble(address)
      if trouble ~= "" then spec_error("clear[" .. tostring(i) .. "]", trouble) end
    end
  end
  local listen = spec.listen
  if listen ~= nil then
    local field, wanted = listen_trouble(listen)
    if field ~= "" then spec_error("listen." .. field, wanted) end
    local backlog = listen.backlog
    if backlog ~= nil and backlog < 1 then
      spec_error("listen.backlog", "nil or an integer >= 1")
    end
    Poll.checked_ns(listen.timeout_ns, "net", "spec.listen.timeout_ns", 3)
    local _ = keepalive_seconds(listen.keepalive_ns, "spec.listen.keepalive_ns", 3)
  end
  local limits = spec.limits
  if limits ~= nil then
    local most = limits.connections
    if most ~= nil and most < 1 then
      spec_error("limits.connections", "nil or an integer >= 1")
    end
  end
  Poll.checked_ns(spec.timeout_ns, "net", "spec.timeout_ns", 3)
  Poll.checked_ns(spec.grace_ns, "net", "spec.grace_ns", 3)
  Poll.checked_ns(spec.handshake_ns, "net", "spec.handshake_ns", 3)
end

--- A listener a server accepts at, and the task accepting there while
--- there is one: none at the server's limit, or once it stops.
local record Accepting
  mut listener: Net.Acceptor
  --- The socket's descriptor; -1 for one of [`Net.ServeSpec.listening`],
  --- which is accepted at with its own `accept`.
  mut fd: integer
  --- Whether it serves in the clear: one of [`Net.ServeSpec.clear`].
  clear: boolean
  mut task?: Poll.Task
  --- The errno the last accept failed with, reported once until another
  --- accept returns; 0 after one that did not fail.
  mut failing: integer
  --- Set once an accept failed as closed for good ([`Failure.closed`]):
  --- it is not accepted at again.
  mut shut?: string
end

--- A server's state for the length of its run. Closing it closes every
--- listener and connection, so a run that raises -- [`on_ready`] or
--- [`on_error`] did -- leaves no socket file behind, and no connection
--- to a task that never started open.
local class Serving
  spec: Net.ServeSpec
  --- The most connections open at once.
  most: integer
  mut open: integer
  mut stopping: boolean
  --- Set from [`Server.suspend`] to [`Server.resume`]: every listener is closed.
  mut suspended: boolean
  accepts: mut {Accepting}
  --- Each connection open, by the task serving it.
  conns: mut {Poll.Task: Net.Conn}
  --- Waits for `stop` to cancel it.
  mut waiter?: Poll.Task
  --- Holds SIGHUP, SIGINT and SIGTERM for the run.
  mut guard?: Signal.Guard
  --- Waits on `guard`: its first signal stops the server, and the next
  --- ends the grace.
  mut watcher?: Poll.Task
  --- Waits for `waiter` to end, then runs [`on_stop`].
  mut stopper?: Poll.Task
  --- Waits out the grace while the server drains.
  mut grace?: Poll.Task
  --- Loads the certificates of `spec.tls` where none are, then renews
  --- them.
  mut renewer?: Poll.Task
  --- Set once a signal has ended the grace.
  mut hurried: boolean
  --- Set while `spec.tls` is loaded for the first time: only `clear`'s
  --- listeners accept meanwhile.
  mut loading: boolean
  --- Woken as `loading` ends, and at a stop.
  loaded: Poll.Notifier
  --- Why the first load of `spec.tls` failed, which stopped the server.
  mut unloaded?: string
  --- Why every listener is closed for good, which stopped the server.
  mut shut?: string
  --- Set once a signal `guard` caught has stopped the server: only
  --- then has the server acted on what the guard holds.
  mut signalled: boolean

  function __close(self)
    for _, accepting in ipairs(self.accepts) do
      local _, _ = accepting.listener:close()
    end
    for _, conn in pairs(self.conns) do
      local _, _ = conn:close()
    end
    local guard = self.guard
    -- Closed, so a signal caught is delivered as it would be without
    -- the server's guard: this runs as the run raises, or after
    -- `serving` has closed or released the guard itself, when closing
    -- again does nothing.
    if guard ~= nil then local _, _ = guard:close() end
  end
end

--- How long a listener waits after an accept failed -- out of
--- descriptors, say -- before it tries again, so a failure that lasts is
--- not retried, and reported, without pause.
local ACCEPT_PAUSE_NS <const> = Clock.ms(100)
--- How long a TLS handshake may take by default ([`Net.ServeSpec`]'s
--- `handshake_ns`).
local HANDSHAKE_NS <const> = Clock.seconds(30)

--- Gives `trouble` to the spec's [`Net.ServeSpec.on_error`], or stderr.
local function report(s: Serving, trouble: string)
  local on_error = s.spec.on_error
  if on_error ~= nil then
    on_error(trouble)
    return
  end
  local _, _ = Fs.stderr:write("net: " .. trouble .. "\n")
end

--- What a protocol raised, with the stack it raised from, which is gone
--- once xpcall returns.
local function traced(err: any): string
  return errors.trace(tostring(err), 2)
end

--- The two halves of accepting, each of which calls the other.
local record Accepts
end

--- Serves `conn` in a task of its own, counted open until the protocol
--- is done with it.
function Accepts.serve(s: Serving, conn: Net.Conn)
  s.open = s.open + 1
  local task: Poll.Task?
  task = Poll.spawn(function()
    local held <close> = conn
    local ok, trouble: boolean, string? = true, nil
    -- With no timeout, a peer that never finishes its hello would hold
    -- the connection for ever, so the handshake comes first under a
    -- deadline of its own. One that fails is served, and its first read
    -- fails; one that runs out is closed.
    local stalled = false
    if s.spec.timeout_ns == nil and held.session ~= nil then
      held:set_timeout(s.spec.handshake_ns or HANDSHAKE_NS)
      local shaken, why = held:handshake()
      held:set_timeout(nil)
      stalled = not shaken and why.kind == "timeout"
    end
    if not stalled then ok, trouble = xpcall(s.spec.serve, traced, held) end
    local _, _ = held:close()
    s.open = s.open - 1
    -- [`Poll.spawn`] runs this once this waits, after it set `task`.
    local mine = assert(task, "net: the task runs before Poll.spawn returned it")
    s.conns[mine] = nil
    Accepts.resume(s)
    if not ok then report(s, tostring(trouble)) end
  end)
  s.conns[task] = conn
end

--- Accepts at `a` while the server is under its limit and not stopping.
--- The limit is checked before each accept with no wait between, so a
--- connection past it is never taken, only left in the backlog.
local function accepting(s: Serving, a: Accepting)
  while not s.stopping and not s.suspended and s.open < s.most do
    local socket, why, errno = raw.accept(a.fd)
    if socket ~= nil then
      a.failing = 0
      local certs = s.spec.tls
      local config = if certs ~= nil and not a.clear then certs:config() else nil end
      if config == nil and certs ~= nil and not a.clear then
        -- A listener for TLS never serves in the clear: `loading` keeps
        -- it from accepting before a load, so this is a Certs that lost
        -- its configuration.
        local _, _ = socket:close()
        report(s, "accepting at " .. named(a.listener.address) ..
            ": no certificates are loaded; closed the connection")
      elseif config == nil then
        local conn = Connection.new(socket, s.spec.timeout_ns)
        conn.listener = a.listener.address
        Accepts.serve(s, conn)
      else
        local conn, refused = Connection.secured(socket, s.spec.timeout_ns, config)
        if conn ~= nil then
          conn.listener = a.listener.address
          Accepts.serve(s, conn)
        else
          report(s, "accepting at " .. named(a.listener.address) .. ": " .. refused.message)
        end
      end
    elseif errno == raw.EAGAIN then
      a.failing = 0
      -- `stop` cancels this wait, as it does the pause below.
      local _, _ = Poll.readable(a.fd)
    else
      -- raw.accept has retried EINTR and passed over a pending
      -- connection that failed, so this failure is the listener's.
      if errno ~= a.failing then
        a.failing = errno
        report(s, "accepting at " .. named(a.listener.address) .. ": " .. why)
      end
      local _, _ = Clock.sleep(ACCEPT_PAUSE_NS)
    end
  end
end

--- Stops `s`, as [`Server.stop`] does.
local function stop(s: Serving)
  if s.stopping then return end
  s.stopping = true
  for _, a in ipairs(s.accepts) do
    local closed, why = a.listener:close()
    if not closed then report(s, why.message) end
    local task = a.task
    if task ~= nil then task:cancel() end
  end
  local renewer = s.renewer
  if renewer ~= nil then renewer:cancel() end
  s.loaded:notify_all()
  assert(s.waiter):cancel()
end

--- Accepts at `a`, one of [`Net.ServeSpec.listening`] or a page's listener, with its own
--- `accept`, while the server is under its limit and not stopping.
local function accepting_from(s: Serving, a: Accepting)
  while not s.stopping and not s.suspended and s.open < s.most do
    local conn, why = a.listener:accept()
    if conn ~= nil then
      a.failing = 0
      if s.stopping or s.suspended then
        local _, _ = conn:close()
        return
      end
      local timeout_ns = s.spec.timeout_ns
      if timeout_ns ~= nil then conn:set_timeout(timeout_ns) end
      local certs = s.spec.tls
      local refused: string? = nil
      if certs ~= nil and not a.clear then
        -- The handshake waits for the connection's first read, as a
        -- socket's of a TLS listener does.
        local config = certs:config()
        if config == nil then
          refused = "no certificates are loaded; closed the connection"
        else
          local secured, trouble = Connection.serves(conn, config)
          if not secured then refused = trouble.message end
        end
      end
      if refused ~= nil then
        local _, _ = conn:close()
        report(s, "accepting at " .. named(a.listener.address) .. ": " .. refused)
      else
        Accepts.serve(s, conn)
      end
    else
      if s.stopping or s.suspended or why.kind == "cancelled" then return end
      if why.kind == "closed" then
        report(s, "accepting at " .. named(a.listener.address) .. ": " .. why.message)
        a.shut = why.message
        local open = false
        for _, other in ipairs(s.accepts) do
          if other.shut == nil then open = true end
        end
        if not open then
          s.shut = "net: all listeners closed permanently: " .. why.message
          -- This task ends by returning: `stop` is not to cancel it.
          a.task = nil
          stop(s)
        end
        return
      end
      -- A timeout is the listener's own limit on an idle accept
      -- (ListenOptions.timeout_ns): nothing failed, so accept again.
      if why.kind ~= "timeout" then
        if a.failing == 0 then
          a.failing = 1
          report(s, "accepting at " .. named(a.listener.address) .. ": " .. why.message)
        end
        local _, _ = Clock.sleep(ACCEPT_PAUSE_NS)
      end
    end
  end
end

--- Accepts at `a` as [`accepting`] does, and where the server is full,
--- calls [`Net.ServeSpec.on_full`] once a connection waits.
local function accept_loop(s: Serving, a: Accepting)
  -- A page's listener has a descriptor to wait on, but no socket.
  local own = a.fd < 0 or Wasm.here
  while true do
    if own then accepting_from(s, a) else accepting(s, a) end
    local on_full = s.spec.on_full
    if s.stopping or s.suspended or a.shut ~= nil or a.fd < 0 or on_full == nil then break end
    -- Full: once a connection comes, the protocol may close one idle.
    -- One that closes meanwhile leaves room, and accepting goes on.
    local _, _ = Poll.readable(a.fd)
    if s.stopping or s.suspended then break end
    if s.open >= s.most then
      local ok, trouble = xpcall(on_full, traced)
      if not ok then report(s, trouble) end
      break
    end
  end
  a.task = nil
end

function Accepts.resume(s: Serving)
  if s.stopping or s.suspended or s.open >= s.most then return end
  for _, a in ipairs(s.accepts) do
    if a.task == nil and a.shut == nil and (a.clear or not s.loading) then
      a.task = Poll.spawn(function() accept_loop(s, a) end)
    end
  end
end

--- Does what [`Server.suspend`] says.
local function suspend(s: Serving)
  if s.stopping or s.suspended then return end
  if #(s.spec.listening or {}) > 0 then
    error("net: a server that accepts at `listening` cannot be suspended: it could not listen there again", 3)
  end
  s.suspended = true
  for _, a in ipairs(s.accepts) do
    local closed, why = a.listener:close()
    if not closed then report(s, why.message) end
    local task = a.task
    if task ~= nil then task:cancel() end
  end
  for _, conn in pairs(s.conns) do
    local _, _ = conn:close()
  end
end

--- Does what [`Server.resume`] says.
local function resume(s: Serving): (true) | (nil, Failure)
  -- What accepted ends first, or it would accept again as a cancelled task, whose waits all fail. Another task may
  -- resume and suspend in each wait, so all are looked at anew after one.
  local at = 1
  while at <= #s.accepts and s.suspended and not s.stopping do
    local a = s.accepts[at]!
    local task = a.task
    if task == nil then
      at = at + 1
    else
      local ended, why = task:join()
      if ended == nil and a.task ~= nil then return nil, why end
      at = 1
    end
  end
  if s.stopping or not s.suspended then return true end
  local opened: mut {Opened} = {}
  for i, a in ipairs(s.accepts) do
    local one, why = listening(a.listener.address, s.spec.listen or {}, 1)
    if one == nil then
      for _, other in ipairs(opened) do
        local _, _ = other.listener:close()
      end
      return nil, why
    end
    opened[i] = one
  end
  for i, one in ipairs(opened) do
    local a = s.accepts[i]!
    a.listener, a.fd, a.failing = one.listener, one.fd, 0
  end
  s.suspended = false
  Accepts.resume(s)
  return true
end

--- Kills `task` where it waits; what a `<close>` handler of it raises is
--- reported, without its stack: the handler raised as its coroutine
--- closed, past any handler that could have traced it.
local function kill(s: Serving, task: Poll.Task)
  local killed, trouble: boolean, any = pcall(function() task:kill() end)
  if not killed then report(s, tostring(trouble)) end
end

--- Waits for every connection open to finish, and then for the renewer,
--- which `stop` cancelled. The tasks of those left once `grace_ns` has
--- passed, or a signal has ended the grace, are killed where they wait,
--- their connections closed first. The renewer ends here, before the
--- server's signal guard does: a guard its source holds in the same task,
--- as a child it runs does, closed after that one would deliver the signal
--- again.
local function drain(s: Serving)
  local stopper = s.stopper
  if stopper ~= nil then local _, _ = stopper:join() end
  local renewer = s.renewer
  if not s.hurried then
    local grace = s.spec.grace_ns
    local deadline = Clock.deadline(grace)
    -- A task of its own, so a signal can end the grace by cancelling it.
    local grace_task = Poll.spawn(function()
      while true do
        local task = next(s.conns)
        if task == nil then break end
        local ended, _ = task:join(Clock.left(deadline))
        if not ended then return end
      end
      if renewer ~= nil then local _, _ = renewer:join(Clock.left(deadline)) end
    end)
    s.grace = grace_task
    local _, _ = grace_task:join()
  end
  local left: mut {Poll.Task} = {}
  for task in pairs(s.conns) do
    left[#left + 1] = task
  end
  for _, task in ipairs(left) do
    -- Closed before the kill, so a `<close>` handler that reads or
    -- writes it fails at once rather than wait; and done here, as a
    -- killed task is not resumed to do what [`Accepts.serve`] does after the
    -- protocol returns.
    -- `left` was listed from `s.conns` above; only a task's own exit or this loop removes its entry.
    local conn = assert(s.conns[task], "net: a listed task lost its connection")
    local _, _ = conn:close()
    kill(s, task)
    s.conns[task] = nil
    s.open = s.open - 1
  end
  if renewer ~= nil then kill(s, renewer) end
end

--- Stops `s` at the first signal its guard takes, and ends its grace at
--- the next, until the task is cancelled.
local function watch(s: Serving)
  local guard = assert(s.guard)
  while true do
    local signal, _ = guard:wait()
    if signal == nil then return end
    if not s.stopping then
      s.signalled = true
      stop(s)
    else
      s.hurried = true
      local stopper = s.stopper
      if stopper ~= nil then stopper:cancel() end
      local grace = s.grace
      if grace ~= nil then grace:cancel() end
    end
  end
end

--- What `on_error` is told before why, while a server has no
--- certificate to serve and tries again for one.
local UNCERTIFIED <const> = "no certificate to serve yet, trying again: "

--- The body of [`Net.serve`]'s run, over listeners of its own.
local function serving(spec: Net.ServeSpec): (true) | (nil, Failure)
  local limits = spec.limits
  local s <close>: Serving = {
    spec = spec, most = (limits and limits.connections) or math.maxinteger,
    open = 0, stopping = false, suspended = false, accepts = {}, conns = {}, hurried = false,
    signalled = false, loading = false, shut = nil, waiter = nil, guard = nil, watcher = nil, stopper = nil,
    grace = nil, renewer = nil, unloaded = nil, loaded = Poll.notifier(),
  }
  local guard, guard_trouble = Signal.guard()
  if guard == nil then return nil, Failure.within(guard_trouble, "net: signal guard") end
  s.guard = guard
  local certs = spec.tls
  local clear = spec.clear or {}
  local addresses: mut {Net.Address} = {}
  for i = 1, #spec.listeners + #clear do
    local in_clear = i > #spec.listeners
    local address = if in_clear then clear[i - #spec.listeners] else spec.listeners[i] end
    local opened, trouble = listening(assert(address), spec.listen or {}, 1)
    if opened == nil then return nil, trouble end
    s.accepts[#s.accepts + 1] = { listener = opened.listener, fd = opened.fd, clear = in_clear, failing = 0 }
    addresses[#addresses + 1] = opened.listener.address
  end
  for _, acceptor in ipairs(spec.listening or {}) do
    s.accepts[#s.accepts + 1] = { listener = acceptor, fd = -1, clear = certs == nil, failing = 0 }
    addresses[#addresses + 1] = acceptor.address
  end
  local server: Net.Server = {
    addresses = addresses,
    stop = function(_self: Net.Server) stop(s) end,
    suspend = function(_self: Net.Server) suspend(s) end,
    resume = function(_self: Net.Server): (true) | (nil, Failure) return resume(s) end,
  }
  -- Nothing notifies it: `stop` cancels the wait. It has no end, so that a server nobody asks sets no timer.
  local never = Poll.notifier()
  local waiter = Poll.spawn(function()
    while not s.stopping do local _, _ = never:wait() end
  end)
  s.waiter = waiter
  local on_stop = spec.on_stop
  if on_stop ~= nil then
    -- Spawned here, not by `stop`, which may be called from a coroutine
    -- a task made, where Poll.spawn raises. A task of its own, so the
    -- watcher stays free to cancel a wait it makes at a second signal,
    -- and what it raises is not taken for the failure of a connection
    -- whose protocol called `stop`.
    s.stopper = Poll.spawn(function()
      local _, _ = waiter:join()
      -- A server whose first load failed never served: it calls nothing.
      if s.unloaded ~= nil then return end
      local ok, trouble = xpcall(on_stop, traced, server)
      if not ok then report(s, tostring(trouble)) end
    end)
  end
  local watcher = Poll.spawn(function() watch(s) end)
  s.watcher = watcher
  local on_ready = spec.on_ready
  local on_listen = spec.on_listen
  if on_listen ~= nil then on_listen(addresses, server) end
  if certs ~= nil then
    -- The first load waits in a task of its own, which `stop` cancels: `clear`
    -- serves meanwhile, so an ACME check reaches it, and a signal ends
    -- the wait.
    s.loading = certs:config() == nil
    s.renewer = Poll.spawn(function()
      if s.loading then
        local loaded, why = certs:begin(function(trouble: string)
          report(s, UNCERTIFIED .. trouble)
        end, function(): boolean return s.stopping end)
        -- A stop or a signal during the load cut it short: no failure.
        if s.stopping then return end
        if not loaded then
          s.unloaded = tostring(why)
          stop(s)
          return
        end
        s.loading = false
        s.loaded:notify_all()
        Accepts.resume(s)
      end
      certs:keep(function(trouble: string) report(s, trouble) end, function(): boolean
        return s.stopping
      end)
    end)
  end
  Accepts.resume(s)
  -- This does not join the load's task: a source that takes no notice of
  -- its cancel would hold back the drain, and its grace.
  while s.loading and not s.stopping do local _, _ = s.loaded:wait() end
  if on_ready ~= nil and not s.loading and not s.stopping then on_ready(addresses, server) end
  local _, _ = waiter:join()
  drain(s)
  watcher:cancel()
  -- Released where a signal stopped the server, which has acted on it;
  -- closed otherwise, so one caught in a drain that `stop` began is
  -- delivered as it would be without this guard.
  local restore_trouble: string
  if s.signalled then
    local _, trouble = guard:release()
    restore_trouble = if trouble ~= nil then trouble.message else "" end
  else
    local _, trouble = guard:close()
    restore_trouble = if trouble ~= nil then trouble.message else "" end
  end
  -- mutation: race: putting back the signal mask and dispositions fails only where the kernel refuses it
  if restore_trouble ~= "" then
    return nil, Failure.new("net: signal restore: " .. restore_trouble)
  end
  local unloaded = s.unloaded
  if unloaded ~= nil then return nil, Failure.new(unloaded) end
  local shut = s.shut
  if shut ~= nil then return nil, Failure.closed(shut) end
  return true
end

--- How [`Net.serve`]'s run went: why it failed, as `serving` or
--- `on_start` said.
local record Served
  mut ok: boolean
  mut failure?: Failure
end

--- Serves `spec.serve` at each of `spec.listeners`, each connection in a
--- task of its own, in a [`Poll.run`] of its own: so it cannot be called
--- in a task of another. It returns true once [`Server.stop`] has been
--- called, or a signal has stopped it, and every task of the run has
--- ended -- each connection's, and any [`Net.ServeSpec.on_ready`] or
--- [`Net.ServeSpec.on_stop`] spawned -- and nil and a Failure, having
--- called nothing but [`Net.ServeSpec.on_start`], where that returns
--- one, or a listener cannot listen (with the Failure [`Net.listen`]
--- gives, its errno kept) or its signal guard cannot be opened, or
--- where the first load of `spec.tls` fails for good
--- ([`Net.ServeSpec.on_listen`] called, and `clear` having served,
--- meanwhile), or, having served, where every listener is closed
--- for good (an accept fails [`Failure.closed`], as a
--- [`cosmic.net.passage`] listener's does once its starter closed it:
--- each is reported once, and the server stops as `stop` stops it), or
--- where the guard cannot restore the dispositions it found. What
--- [`Net.ServeSpec.on_ready`] or [`Net.ServeSpec.on_error`] raises, it raises,
--- having closed every listener and connection.
---
--- One connection's failure is its own: what its protocol raises is
--- given to [`Net.ServeSpec.on_error`], the connection is closed, and the
--- rest are served on. A connection still open `grace_ns` after the
--- stop is closed, and its task killed where it waits
--- ([`Poll.Task.kill`]): the protocol is not resumed, but its `<close>`
--- variables are closed -- where a read or write of the connection
--- fails at once, and any other wait raises -- and what one of them
--- raises is reported the same way, without its stack.
--- A protocol that loops without waiting -- calling read after
--- "net: the connection is closed", which fails without waiting, or computing
--- without end -- cannot be killed: it holds the thread, and so every
--- task of the run and Net.serve's return, until it waits.
---
--- SIGHUP, SIGINT and SIGTERM stop the server as [`Server.stop`] does: it holds
--- a [`Signal.guard`] for its run, and the first signal of either kind
--- stops it. One more while it drains ends `grace_ns` at once, the
--- connections still open and a load of certificates killed. Where a
--- signal stopped it, the guard is released, not closed, so Net.serve returns true
--- without the signal delivered again; a caller that would know of it,
--- or die of it, holds a [`Signal.guard`] of its own around the call,
--- which sees it too. A signal the server did not stop on, one in a
--- drain [`Server.stop`] began, is delivered again as the guard closes,
--- as it would be without it; so is any signal caught where a listener
--- cannot listen or [`Net.ServeSpec.on_ready`] or [`Net.ServeSpec.on_error`]
--- raises. A
--- [`Child.run`] in a protocol holds a guard inside the server's, so a
--- signal ends its child as it would anywhere, and a run begun after
--- the signal runs to its end. A wait that holds the thread rather than
--- waiting through the run (`h:wait` on a child a protocol started)
--- reads the server's guard, and ends at a signal.
function Net.serve(spec: Net.ServeSpec): (true) | (nil, Failure)
  checked_spec(spec)
  if Poll.in_task() then
    error("net: serve starts its own Poll.run and cannot run inside another task. To connect " ..
        "from the same program, call serve outside Poll.run and connect from a task `spec.on_ready` " ..
        "spawns (`Poll.spawn`), or use `Net.with_loopback`", 2)
  end
  local served: Served = { ok = true, failure = nil }
  Poll.run(function()
    local on_start = spec.on_start
    if on_start ~= nil then
      local started, why = on_start()
      if not started then
        -- A Lua caller may give no Failure: the run still fails.
        served.ok, served.failure = false, why
        return
      end
    end
    local ok, why = serving(spec)
    if not ok then served.ok, served.failure = false, why end
    local on_end = spec.on_end
    if on_end ~= nil then on_end() end
  end)
  local failure = served.failure
  if failure ~= nil then return nil, failure end
  if not served.ok then
    return nil, Failure.new("net: spec.on_start failed with no error message")
  end
  return true
end

--- What [`Net.with_loopback`] holds while its body runs.
local class Standing
  listener: Net.Listener
  mut acceptor?: Poll.Task
  --- Each connection open, by the task serving it.
  conns: mut {Poll.Task: Net.Conn}
  mut stopped: boolean

  --- Stops listening and ends every task: each connection is closed and
  --- its task killed where it waits, as [`Net.serve`] ends those its
  --- grace leaves. Returns what a task's `<close>` handler raised as it
  --- was killed, or "".
  function stop(self): string
    if self.stopped then return "" end
    self.stopped = true
    local _, _ = self.listener:close()
    local tasks: mut {Poll.Task} = {}
    local acceptor = self.acceptor
    if acceptor ~= nil then tasks[1] = acceptor end
    for task, conn in pairs(self.conns) do
      local _, _ = conn:close()
      tasks[#tasks + 1] = task
    end
    local trouble = ""
    for _, task in ipairs(tasks) do
      local killed, why: boolean, any = pcall(function() task:kill() end)
      if not killed then
        -- Nothing is killed from a task that is itself being killed, or
        -- while the run closes its tasks: there a cancel ends the task
        -- at its next wait. A kill that raised what a handler did has
        -- ended the task, and the cancel does nothing.
        task:cancel()
        if trouble == "" then trouble = tostring(why) end
      end
    end
    return trouble
  end

  function __close(self)
    local _ = self:stop()
  end
end

--- Serves `serve` at a TCP port of the loopback, 127.0.0.1, that the
--- kernel chooses, for as long as `body` runs: `body` is called with
--- the port, and each connection made to it meanwhile is given to
--- `serve` in a task of its own, which closes the connection once
--- `serve` returns. Once `body` returns or raises, the listener is
--- closed, and every connection still open is closed and its task
--- killed where it waits ([`Poll.Task.kill`]). A task `serve` spawned
--- itself is its own to end.
---
---     Net.with_loopback(function(conn: Net.Conn)
---       for line in Stream.lines(conn):each() do assert(conn:write(line .. "\n")) end
---     end, function(port: integer)
---       local client <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
---       assert(client:write("hello\n"))
---       assert(Stream.lines(client):next() == "hello")
---     end)
---
--- `body` runs where [`Poll.within`] calls it: in the calling task where
--- a run is in progress, and in a run of its own otherwise, which ends
--- once every task `body` spawned has. The connections are served only
--- while `body` waits through the run -- a [`cosmic.net`] wait, a
--- [`Clock.sleep`], a join, [`Http.get`] -- so a call in it that holds
--- the thread never gets a response.
---
--- Unlike [`Net.serve`] it holds no failure apart: what `serve` raises
--- ends the run, as any task's error does, and so does a failure to
--- accept. What `body` raises it raises, the server ended first.
--- Where `body` returned, it raises the message of what a `<close>`
--- handler of `serve` raised as its task was killed, the first of
--- them. It raises where the loopback cannot be listened at, and in a
--- run but outside a task's own coroutine. Where the calling task is
--- itself killed while `body` waits, nothing can be killed from it:
--- each connection is closed and its task cancelled
--- ([`Poll.Task.cancel`]), to end at its next wait.
function Net.with_loopback(serve: function(conn: Net.Conn), body: function(port: integer))
  Poll.within(function()
    local listener, refused = Net.listen(Net.tcp("127.0.0.1", 0))
    if listener == nil then error("net: with_loopback: " .. tostring(refused), 0) end
    local standing <close>: Standing = { listener = listener, acceptor = nil, conns = {}, stopped = false }
    standing.acceptor = Poll.spawn(function()
      while true do
        local conn, why = listener:accept()
        if conn == nil then
          if standing.stopped or why.kind == "cancelled" then return end
          error("net: with_loopback: accepting at " .. named(listener.address) .. ": " .. tostring(why), 0)
        end
        local task: Poll.Task?
        task = Poll.spawn(function()
          local held <close> = conn
          serve(held)
          -- [`Poll.spawn`] runs this once the acceptor waits, after it set `task`.
          standing.conns[assert(task, "with_loopback: the task runs before Poll.spawn returned it")] = nil
        end)
        standing.conns[task] = conn
      end
    end)
    local port = assert(listener.address.port, "a TCP listener names its port")
    body(port)
    local trouble = standing:stop()
    if trouble ~= "" then error(trouble, 0) end
  end)
end

return Net
