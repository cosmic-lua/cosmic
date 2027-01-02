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
--- Use [`ListenOptions`]' `mode` and `stale` for a server at a fixed socket file that only its own user may reach,
--- replacing a stale socket left by a previous server that died without removing it:
---
---     local opts: Net.ListenOptions = { mode = 0x180, stale = "replace" }
---     local server <close> = assert(Net.listen(Net.unix("/run/app/app.sock"), opts))
---
--- A connection is one object for both directions. `shutdown("write")` signals the end of what you sent while you
--- still read the peer's response, which suits a protocol whose request ends at end of file. Do not half-close after
--- a framed request (HTTP or a length prefix): a server may treat the half-close as the client closing and send no
--- reply. For HTTP over a unix socket, use [`Http.request`] with `via`. The direction is a [`Net.Shutdown`] ("read",
--- "write" or "both"), and any other string does not compile.
---
--- Every wait (connect, accept, read) lasts at most the object's timeout, which has no limit by default and is
--- changed with [`set_timeout`]. A whole write also shares that single timeout across all its waits, so a peer
--- reading one byte per wait cannot hold a write forever. Each wait fails with [`Poll.TIMEOUT`] on timeout. Outside a
--- task, each wait also ends with "interrupted" within a tenth of a second when the innermost open [`Signal.guard`]
--- catches SIGHUP, SIGINT or SIGTERM, as in [`cosmic.http`]. A listener's and a UDP socket's methods, and a
--- connection's `read`, `write` and `close`, return these as a [`Failure`] with the same message: kind "timeout" for
--- a timeout, and kind "cancelled" for "interrupted" and "cancelled".
---
--- Inside a [`Poll.run`] ([`cosmic.poll`]) task, connect, accept, read and write wait through the run so other tasks
--- continue; a server handles each connection in its own task. In a task, a signal does not end a wait, and a
--- cancelled task's wait fails with "cancelled". A cancelled task's accept, receive and read fail with "cancelled"
--- even when they would not wait. Outside a task, a wait blocks the thread until it ends.
---
--- [`Net.serve`] runs that server for any protocol: it calls a handler function for each connection accepted at any
--- of its listeners, and a handler failure closes only that connection.
---
--- [`Net.datagram`] binds a UDP socket, which sends and receives whole datagrams, each to or from its own address,
--- with no connection and no guarantee of delivery.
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
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Mounts = require("internal.cosmic.mounts")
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

--- Checked before taking a connection or datagram: an immediate hit never waits (where cancellation is otherwise
--- noticed), and a call whose wait just ended may have been cancelled before it resumes.
local task_cancelled = assert(Waits.cancelled, "net: cosmic.poll sets cancelled as it loads")

--- Called before accept or receive takes anything: a loop whose socket always has data queued never waits, so no
--- other task could run to cancel it. Read the socket's timeout before calling `give_way` (another task may change
--- the timeout meanwhile) and check whether the socket is still open after.
local give_way = assert(Waits.give_way, "net: cosmic.poll sets give_way as it loads")

-- A listener is an instance of [`SocketListener`], which implements the public interface. Each instance costs one
-- table and no closure: methods live on the class via `__index` and state lives in fields. (A connection is
-- [`Connection.Conn`] in internal/cosmic/connection.tl.) See the note in cosmic/stream.tl on why the public types are
-- interfaces. An unclosed listener needs no __gc because the collector closes the socket it exclusively holds.

--- Returns `address` formatted for a failure: its path, or its host and port (with an IPv6 host in brackets).
local function named(address: raw_socket.Address): string
  if address.kind == "unix" then
    local path = assert(address.path, "a unix address has the path Net.unix gave it")
    return path
  end
  return Ip.authority(assert(address.host), address.port)
end

--- Returns the message for a failed call. Uses specific wording for a deadline or signal, and adds details errno
--- omits: the length bound for a name too long, what a host must be, and that EAGAIN on a unix listener means its
--- backlog is full.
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

--- Returns a Failure worded `text` for a call that failed with `errno` (0 when no system call failed).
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
  --- Internal: in a web page, the port of its loopback.
  port?: integer
  --- Internal: see `socket`.
  mut open: boolean
  -- Set by [`set_timeout`], and given to each connection accepted after.
  -- Nil for no limit.
  mut limit?: integer

  --- Sets the default wait time for `accept`, in nanoseconds (0 or more, or nil for no limit). Raises an error naming
  --- `timeout_ns` at the caller for a value no wait can last. Connections accepted afterward start with the same
  --- timeout.
  function set_timeout(self, timeout_ns: integer?)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    self.limit = timeout_ns
  end

  --- Returns the next connection, waiting up to `timeout_ns` (or the listener's default). Returns nil and a
  --- [`Failure`] if no connection arrives: "timeout" when the wait ends, "cancelled" if the [`Poll.run`] task is
  --- cancelled or a [`Signal.guard`] catches a signal (message "interrupted"), "closed" if the listener is closed, or
  --- "system" with the errno and the system's message. In a cancelled task, `accept` fails even if a connection is
  --- ready, leaving that connection for the next call.
  function accept(self, timeout_ns?: integer): (Connection.Conn) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    timeout_ns = timeout_ns or self.limit
    give_way()
    local fd = self.fd
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.closed("net: the listener is closed") end
      local port = self.port
      if port ~= nil then
        local connection, trouble = Pages.accept(port, self.address, self.limit)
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
      local path, port = self.address.path, self.port
      if path ~= nil and port ~= nil then Pages.forget(path, port) end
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
  --- The interface that datagrams leave by. Use one of its IPv4 addresses for an IPv4 socket, or its index for an
  --- IPv6 socket ([`Net.interfaces`] lists both).
  via?: string | integer
  --- How many hops a datagram lives, from 0 to 255 (IPv4's TTL, IPv6's hop limit). The system default of 1 keeps it
  --- on the interface's own network, and 0 keeps it on this machine.
  hops?: integer
  --- Whether local members of the group receive the datagrams too, including this socket if it joined. Enabled by the
  --- system's default. On Linux, datagrams leaving on a loopback interface reach local members regardless of this
  --- setting.
  loop?: boolean
end

--- Raises at `level` above the caller if `via` does not match the address family: an integer index for IPv6, or an
--- address string for IPv4.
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

--- Returns the failure message for a refused membership: errno's wording, plus what EINVAL leaves unsaid.
local function membership_trouble(group: string, why: string, errno: integer): string
  if errno == raw.EINVAL then
    return group .. ": " .. why .. " (the group must be a numeric IPv4 or IPv6 multicast address, " ..
      "and an IPv4 interface a numeric address)"
  end
  return group .. ": " .. why
end

--- A bound UDP socket, returned by [`Net.datagram`]. It is a class, so a `<close>` local can hold it. An unclosed
--- instance needs no __gc because the garbage collector closes its underlying socket.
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

  --- Sets the default wait time for `send` and `receive`, in nanoseconds (0 or more, or nil for no limit). Raises an
  --- error naming `timeout_ns` at the caller for a value no wait can last.
  function set_timeout(self, timeout_ns: integer?)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    self.limit = timeout_ns
  end

  --- Sends `data` (which may be empty) as one datagram to the [`Net.udp`] address `to`. Returns true once the system
  --- accepts the whole datagram, which does not guarantee arrival. Returns nil and a [`Failure`] without sending if
  --- the call fails: "timeout" when the wait ends, "cancelled" if the [`Poll.run`] task is cancelled or a signal is
  --- caught, "closed" if the socket is closed, or "system" with the errno. Raises if `data` is over 65535 bytes, if
  --- `to` is not a UDP address, or if its port is past 65535.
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

  --- Returns the next whole datagram and the address it came from, waiting up to `timeout_ns` (or the socket's
  --- default). Returns nil and a [`Failure`] if no datagram arrives: "timeout" when the wait ends, "cancelled" if the
  --- [`Poll.run`] task is cancelled or a signal is caught, "closed" if the socket is closed, or "system" with the
  --- errno. In a cancelled task, `receive` fails even if a datagram is ready, leaving that datagram for the next
  --- call. Datagrams arrive in no guaranteed order, and datagrams dropped by the network or a full buffer never
  --- arrive. If `into` is a packet returned by an earlier call, `receive` reuses and returns that table and its
  --- address instead of allocating new ones.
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

  --- Joins the multicast `group` (a numeric IPv4 or IPv6 address) on the interface named by `via` (see
  --- [`cosmic.net`], or nil for the system's choice), so the socket receives datagrams sent to that group at its
  --- port. To receive them, bind the socket to the wildcard host ("0.0.0.0" or "::") or to the group itself, not to
  --- an address of the machine. A socket can join many groups, and one group on several interfaces. Closing the
  --- socket leaves all groups. Returns nil and a [`Failure`] if it cannot join: when `group` is not a multicast
  --- address, is already joined on that interface ("Address in use"), or the interface does not exist. Raises if
  --- `via` has the wrong form for the group's address family.
  function join(self, group: string, via?: string | integer): (true) | (nil, Failure)
    checked_via(via, group:find(":", 1, true) ~= nil, 2)
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    local ok, why, errno = raw.membership(self.fd, group, via, true)
    if not ok then return nil, refusal(errno, membership_trouble(group, why, errno)) end
    return true
  end

  --- Leaves `group` on the interface named by `via`, matching the call to `join`. Returns nil and a [`Failure`] if
  --- the socket is not a member of `group` on that interface. Raises on the same invalid arguments as `join`.
  function leave(self, group: string, via?: string | integer): (true) | (nil, Failure)
    checked_via(via, group:find(":", 1, true) ~= nil, 2)
    if not self.open then return nil, Failure.closed("net: the socket is closed") end
    local ok, why, errno = raw.membership(self.fd, group, via, false)
    if not ok then return nil, refusal(errno, membership_trouble(group, why, errno)) end
    return true
  end

  --- Sets how this socket sends datagrams to a multicast group. Applies each non-nil field of `opts` in the order
  --- `via`, `hops`, `loop`. Returns nil and a [`Failure`] at the first setting the system refuses (such as a `via`
  --- that is not an interface on this machine), leaving earlier fields set. Raises if `via` has the wrong form for
  --- the socket's address family, or if `hops` is outside 0 to 255.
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
  --- A socket address, as built by [`Net.unix`] and [`Net.tcp`]. Has a `kind` of "unix" with a socket file `path`, or
  --- "tcp" or "udp" with a numeric `host` and a `port`. This is the raw socket module's own record.
  type Address = raw_socket.Address

  --- A bound UDP socket, returned by [`Net.datagram`]. A class, so a
  --- `<close>` local holds one.
  type Datagram = UdpSocket

  --- One datagram a [`Datagram`]'s `receive` returns: its `data`, whole
  --- and possibly empty, and the "udp" `address` it came from.
  type Packet = raw_socket.Packet

  record DatagramOptions
    --- How long `send` and `receive` wait, in nanoseconds (0 or more, or nil for no limit).
    timeout_ns?: integer
    --- Lets other sockets, in this process or another, bind the same address and port if they also set this. Several
    --- programs use this to receive one multicast group at its port, and each member gets every datagram sent to the
    --- group. A datagram sent to the port alone, not to a group, goes to whichever socket the system picks.
    shared?: boolean
    --- Prevents an IPv6 socket from receiving IPv4 datagrams. Unless the system defaults otherwise, a socket at "::"
    --- also accepts IPv4 datagrams from mapped addresses (`::ffff:192.0.2.1`) and holds its port for both families.
    --- Set this on the IPv6 socket when binding separate IPv4 and IPv6 sockets to the same port. Ignored for an IPv4
    --- address.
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
    --- Its index, from 1. Used as `via` for an IPv6 group.
    index: integer
    --- Whether it is up.
    up: boolean
    --- Whether it is a loopback interface.
    loopback: boolean
    --- Whether it carries multicast.
    multicast: boolean
    --- Its numeric IPv4 and IPv6 addresses, empty if the interface has none. Link-local IPv6 addresses omit their
    --- zone. An IPv4 address can be used as `via` for an IPv4 group.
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
    --- How long `accept` waits, in nanoseconds (0 or more, or nil for no limit). Accepted connections start with the
    --- same timeout.
    timeout_ns?: integer
    --- How many connections can wait to be accepted (64 by default). Beyond this limit, a unix connection fails at
    --- once, while a TCP connection waits or is reset depending on the kernel (see [`ConnectOptions.timeout_ns`]).
    backlog?: integer
    --- A unix socket file's permission bits, from 0 to 0x1ff (for example, 0x180 for 0600, owner only). Set before
    --- the socket listens, so no connection is made before the permissions apply. Nil uses the umask. Linux checks
    --- write permission at each connect. POSIX leaves this to the system, so a directory that others cannot search is
    --- the portable guard. In a sandbox, this needs the `fattr` calls. A TCP listener ignores it.
    mode?: integer
    --- What a unix listener does where a file is at its path already
    --- (see [`Stale`]): "refuse", the default, or "replace". A TCP
    --- listener ignores it.
    stale?: Stale
    --- Keepalive for each accepted TCP connection, as [`ConnectOptions.keepalive_ns`] describes: 60 seconds by
    --- default, or 0 for none. Set on the listener, so accepted connections inherit it. A listener adopted by
    --- [`Net.listener_from`] or [`Net.receive_listeners`] shares its socket with `fd`'s holder. This setting
    --- (including the default) therefore applies to that holder and every other process holding the socket, such as
    --- an inherited systemd socket. A unix listener ignores it.
    keepalive_ns?: integer
  end

  --- What a unix listener does when a file already exists at its path. "refuse" fails with "Address in use".
  --- "replace" takes over a stale socket file (one that refuses a connect because no server listens there) by
  --- removing it and binding again. The probe is a real connect, so a live server accepts it and sees it close at
  --- once. In a web page the probe is whether the port that the file names is free, which the server does not see. Any result other than a refused connect counts as a live server and fails with "Address in use", as does a
  --- file that changes during the check. A connect refused by file permissions fails with "Permission denied". A
  --- non-socket file fails with "Not a socket" (ENOTSOCK), including symlinks, which are never followed. In every
  --- failure case, the existing file is left alone. When two listeners replace the same path at once, one listens and
  --- the other finds it there. Each holds a directory lock (`flock`) from checking the file until it listens, waiting
  --- up to 5 seconds (like a sleep) for the holder. Without the lock, two starters can take the path from each other
  --- because a bound listener not yet listening reads as stale, and one that finds its file gone fails with "Address
  --- in use". The lock is not held when the directory cannot be read or locked, when another holder keeps it past 5
  --- seconds, or when the starter does not replace. Cancellation ends the wait. Outside a task, a signal caught by
  --- the innermost [`Signal.guard`] also ends the wait. In both cases, the listen fails. A process with write access
  --- to the directory can put its own socket file at the path between the last check and the remove and lose it (it
  --- could already remove the file at any time). On macOS, a connect to a server with a full backlog is also refused,
  --- so that server reads as stale.
  enum Stale
    "refuse"
    "replace"
  end

  --- A socket listening at an address, returned by [`Net.listen`]. A class,
  --- so a `<close>` local holds one.
  type Listener = SocketListener

  --- A source of connections for a server, taken by [`Net.ServeSpec.listening`]: either a [`Listener`] or a listener
  --- from another carrier such as [`cosmic.netstack`].
  interface Acceptor
    --- Where it listens.
    address: Address
    --- Returns the next connection, waiting up to `timeout_ns` (nil for the acceptor's own limit). Returns nil and a
    --- [`Failure`] if no connection arrives: kind "cancelled" in a cancelled task, or kind "closed" when no more
    --- connections will arrive ([`Failure.closed`]).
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
    --- When true, fail if one address family's query fails (server failure or timeout, not "no such name" or "no
    --- address") while the other succeeds, instead of returning partial results. Use this when you need every address
    --- a name has. The failure message names the family, such as "the IPv6 lookup: name server failed". A name in the
    --- hosts file is resolved from that file for both families.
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
    --- Timeout in nanoseconds, from 0; nil for no limit. When `connect_ns` is nil, this bounds host lookup and
    --- connecting together. Like [`ConnectOptions.timeout_ns`], it also bounds each wait of the TLS handshake and any
    --- single read or write.
    timeout_ns?: integer
    --- Total timeout for host lookup, connecting, and the TLS handshake combined, replacing `timeout_ns` for those
    --- steps. `timeout_ns` still bounds the handshake with one address and each wait after. Use this when one
    --- deadline covers more steps than the dial.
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
    --- One or more numeric addresses to dial instead of looking up the host, such as an address from a DERP map. The
    --- host is not looked up but still names the server for `tls`.
    addresses?: {string}
    --- How long a connection attempt goes unanswered before the next
    --- address is tried beside it: RFC 8305's Connection Attempt Delay,
    --- 250 ms by default, from 10 ms to 2 seconds. An attempt that fails
    --- starts the next one at once.
    attempt_delay_ns?: integer
    --- When true, connects only to public addresses. Use this for untrusted hosts, such as a URL from a user. Just
    --- before dialing, each address (whether looked up or given) is checked against the classes the sandbox's network
    --- relay refuses: loopback and unspecified, private, carrier-grade NAT, link-local, multicast and broadcast,
    --- cloud metadata services, documentation, benchmarking, reserved and other special ranges, every IPv6 address
    --- outside 2000::/3, and any IPv6 address carrying an IPv4 address (mapped, NAT64, 6to4). It is also checked
    --- against this machine's own addresses ([`Net.interfaces`]). Refused addresses are skipped, and the dial fails
    --- if none remain. No second lookup is made, so a name cannot return one address to the check and another to the
    --- connection. False by default.
    public_only?: boolean
    --- When true, connects by the system's own network, even if another program serves the files of `/net`
    --- ([`cosmic.net.srv`]). The environment's proxy is still used: see `proxy`. False by default.
    direct?: boolean
    --- When false, connects through no proxy, even if the environment names one. True by default.
    proxy?: boolean
  end

  --- What [`Net.serve`] serves, and how. A value out of range (no
  --- listener, an address no listener can take, a limit under 1, a
  --- timeout out of range) raises, naming the field.
  record ServeSpec
    --- One or more addresses to listen on. The server opens and closes each listener, so it owns every socket file it
    --- creates and removes it on stop. Leave empty when `listening` provides all listeners.
    listeners: {Address}
    --- Already-open listeners, in addition to `listeners`. The server accepts from each using its own `accept` and
    --- closes it on stop. For example, passing a [`cosmic.netstack`] stack's listeners lets a protocol serve over a
    --- tunnel as over a socket. Their connections use TLS when `tls` is given (as `listeners` do; use `clear` for a
    --- listener in the clear beside them) and are in the clear otherwise. They count against `limits.connections`. At
    --- the limit, a connection waits in its listener and `on_full` is not called. Their addresses follow those of
    --- `listeners` and `clear` in what `on_ready` receives.
    listening?: {Acceptor}
    --- The protocol: run once for each connection accepted, in a task of
    --- its own, which closes the connection once it returns or raises.
    --- What it raises goes to [`Net.ServeSpec.on_error`], and the server goes
    --- on.
    serve: function(conn: Conn)
    --- What a server takes on at most.
    record Limits
      --- Maximum number of connections open at once, from 1; nil for no limit. At the limit, no listener accepts, so
      --- incoming connections wait in the listener's backlog until an open connection closes. Past the backlog, a
      --- unix connection fails at once, and a TCP connection waits or is reset by the kernel (see
      --- [`ConnectOptions.timeout_ns`]).
      connections?: integer
    end
    --- Bounds on what the server takes on; nil for none.
    limits?: Limits
    --- Serves every connection of `listeners` over TLS using these certificates (see [`cosmic.tls`]). Nil to serve in
    --- the clear. If the certificates are not loaded yet, the server loads them once every listener is listening,
    --- before accepting on `listeners` or calling `on_ready`. Meanwhile, connections wait in their listener's backlog
    --- while `clear` listeners serve, so a source can wait on what `clear` serves, such as an ACME http-01 check
    --- ([`Acme.auto`]). If a source fails, [`Net.serve`] fails unless [`Tls.CertsOptions.again`] says to retry, as
    --- [`Acme.auto`] does when the CA does not answer. In that case, the failure goes to `on_error` and the server
    --- retries until it has the certificates. A stop or signal meanwhile stops the server as at any other time. The
    --- server renews certificates in a task during its run as they come due. Renewal failures go to `on_error`, and
    --- the old certificates stay in use meanwhile. A connection's handshake runs on its first read or write, or on
    --- [`Net.Conn`]'s `handshake`, under its timeout like any read. A handshake that fails causes that read and every
    --- read after to fail. With no `timeout_ns`, the handshake runs before `serve` receives the connection, within
    --- `handshake_ns`. A connection whose handshake fails for another reason is still given to `serve`.
    tls?: Tls.Certs
    --- Addresses to listen on in the clear beside `listeners` when `tls` is set, such as port 80 for HTTP redirects
    --- to HTTPS and ACME's http-01 check. Their connections go to `serve` too, and [`Net.Conn`]'s `tls` tells them
    --- apart. Raises without `tls`, which already serves every listener in the clear.
    clear?: {Address}
    --- Options for listening on each address in `listeners` and `clear`: a unix socket file's `mode` and `stale`
    --- handling, `backlog`, and `accept`'s `timeout_ns` (which only bounds each wait of the server's accepts). Nil
    --- uses [`Net.listen`]'s defaults.
    listen?: ListenOptions
    --- Each connection's `timeout_ns`, from 0: how long any one read wait or any whole write may take. Nil sets no
    --- limit.
    timeout_ns?: integer
    --- Total time a connection's TLS handshake may take when `timeout_ns` is nil, from 0 (30 seconds by default). A
    --- connection whose handshake times out is closed and never served. When `timeout_ns` is set, it bounds each read
    --- of the handshake instead.
    handshake_ns?: integer
    --- How long open connections have to finish on stop, from 0, before they are closed and their tasks killed
    --- ([`Poll.Task.kill`]). Nil waits for every connection to finish. An in-progress `tls` load, which stopping
    --- cancels, has the same grace period.
    grace_ns?: integer
    --- Called in a task of the server's run once every listener is listening and `tls` has first loaded. Receives
    --- each bound address (including kernel-chosen ports for port 0) in the order of `listeners` then `clear`, and
    --- `server` to stop it. Never called if the server stops first. Tasks it spawns are part of the run, so
    --- [`Net.serve`] waits for them too. If it raises, [`Net.serve`] closes every listener and raises the error.
    on_ready?: function(addresses: {Address}, server: Server)
    --- Called once every listener is listening, with the same arguments as `on_ready`. Runs before `tls` first loads,
    --- while a source may wait on what `clear` serves. Use it to learn the kernel-chosen port for a `clear` listener
    --- at port 0, so a checker (such as a test's ACME server) can reach it. Not called if a listener cannot be
    --- opened. If it raises, [`Net.serve`] closes every listener and raises the error.
    on_listen?: function(addresses: {Address}, server: Server)
    --- Called once in a task of the server's run before its signal guard is held, `tls` first loads, or any listener
    --- opens. A protocol uses it to ready what it serves, such as opening a database or fetching data, and may wait
    --- on [`cosmic.poll`]. If it returns a [`Failure`], [`Net.serve`] stops before listening and returns that
    --- failure. If it raises, [`Net.serve`] raises the message with its stack. Signals during `on_start` behave as
    --- they would without a server. Any task it spawns belongs to the run, so [`Net.serve`] waits for it and it must
    --- end once the server stops (see `on_stop`).
    on_start?: function(): (true) | (nil, Failure)
    --- Called once in a task of the server's run if `on_start` did not fail. Runs after serving ends (whether
    --- stopped, or failed before serving such as a failed first `tls` load) and before the run waits for its tasks.
    --- Use it to end what `on_start` started, such as a [`cosmic.tailnet`] node's tasks, so the run can finish. If it
    --- raises, [`Net.serve`] raises the error.
    on_end?: function()
    --- Called once in a task of the server's run when the server begins to stop (via [`Server.stop`] or a caught
    --- SIGHUP, SIGINT, or SIGTERM), after every listener closes. Receives `server`. Never called if the server fails
    --- or raises before stopping. A protocol uses it to close idle connections it tracks, so idle clients do not
    --- stall the drain for `grace_ns` (or forever when `grace_ns` is nil). Close connections here rather than
    --- waiting: the drain and `grace_ns` start only after `on_stop` returns. A second signal cancels its wait
    --- ([`Poll.Task.cancel`]) when ending the grace period, but not waits in tasks it spawned, which [`Net.serve`]
    --- also waits for. Errors it raises go to [`Net.ServeSpec.on_error`] with their stack, and the server still
    --- stops.
    mut on_stop?: function(server: Server)
    --- Called in a task of the server's run when the server is at `limits.connections` and a connection waits in a
    --- listener's backlog. A protocol uses it to close an idle connection so the waiting one can be served. A
    --- listener calls it once when full with a waiting connection, and again only after a connection closes if it is
    --- still full with one waiting (about once per waiting client). Close a connection here rather than waiting.
    --- Errors it raises go to [`Net.ServeSpec.on_error`] with their stack. When nil, a waiting connection waits until
    --- an open one closes on its own.
    on_full?: function()
    --- Called with the error and stack a protocol raised for a connection, or why a listener failed to accept. When
    --- nil, each error is written to stderr. If `on_error` raises, [`Net.serve`] closes every listener and connection
    --- and raises the error, as an error in [`Poll.run`] does.
    on_error?: function(trouble: string)
  end

  --- A server [`Net.serve`] runs, handed to its [`Net.ServeSpec.on_ready`]
  --- and [`Net.ServeSpec.on_stop`].
  record Server
    --- Where each listener listens, as [`Net.ServeSpec.on_ready`] was given.
    addresses: {Address}
    --- Stops the server from any task of its run. Closes every listener at once and calls [`Net.ServeSpec.on_stop`]
    --- in its own task. [`Net.serve`] returns once every task of its run ends. Connections still open after
    --- `grace_ns` are closed and their tasks killed, along with any `tls` load still under way. Stopping a server
    --- that is already stopping does nothing.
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

--- Returns the UDP address for `port` at `host` (numeric, as in [`Net.tcp`]), used to bind a [`Net.datagram`] or
--- address a datagram.
function Net.udp(host: string, port: integer): Net.Address
  return { kind = "udp", host = host, port = port }
end

--- Returns whether `address` reaches only this machine: a socket file, or a loopback host in 127.0.0.0/8 or ::1
--- (including IPv4-mapped IPv6 forms such as `::ffff:127.0.0.1`). A host is parsed as a numeric address in the
--- system's peer format, never as a name, so `localhost` and `127.0.0.1.example` are not loopback. A bare host string
--- is read like [`Net.tcp`]'s host.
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
    address = address, socket = socket, fd = fd, port = nil, open = true, limit = timeout_ns }
  return { listener = listener, fd = fd }
end

--- Result of [`connection`]: the socket, or the error string and its `errno` (formatted by `said`). `errno` is 0 for
--- a wait's own [`Poll.TIMEOUT`], "cancelled" in a task, or [`Poll.INTERRUPTED`] outside one.
local record Attempt
  socket?: raw_socket.Socket
  trouble?: string
  errno?: integer
end

--- A socket being connected in a task. Closed if the task leaves it unclaimed (including when a run tears down while
--- it waits) instead of waiting for garbage collection.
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

-- Returns the validated servers from `listed`, false when `listed` is nil (use system servers), or nil and a Failure
-- when a host is not an address. Raises at `level` (counted from the caller) for an invalid server list.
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

--- Resolves `name` and returns every IPv4 and IPv6 address from the system configuration (resolv.conf and hosts) or
--- from `servers` and the hosts file. No address is dropped or filtered, so a caller that rejects an address can
--- reject the name. If one family's query fails and the other succeeds, the result holds the addresses received,
--- unless [`ResolveOptions.complete`] requires all families or none. A caller that checks addresses connects only to
--- those returned and never looks the name up again. A numeric IPv4 or IPv6 address (as [`Net.tcp`] takes) resolves
--- to itself without a query. `HOSTALIASES` is ignored. A name with fewer dots than resolv.conf's ndots may be tried
--- under `search` domains first, so a single-label name can resolve under one. `LOCALDOMAIN` replaces them. With
--- neither set, there are no search domains, and the host's own name supplies none. Each server is queried twice
--- regardless of resolv.conf's `attempts`. On macOS, resolv.conf holds only the default resolver's servers.
--- Domain-specific servers from a VPN or /etc/resolver (listed by `scutil --dns`) are not queried. `servers` and
--- `hosts_file` are for tests and trusted callers, never for values chosen by a sandboxed program. When `servers` is
--- given, system resolver configuration (resolv.conf, nsswitch.conf, `LOCALDOMAIN`, and `RES_OPTIONS`) is ignored.
--- The name is queried as written with no `search` domain, though the hosts file is still read.
---
---     local found = assert(Net.resolve("localhost", { timeout_ns = Clock.seconds(5) }))
---     for _, resolved in ipairs(found) do print(resolved.address, resolved.family) end
---
--- Fails with "name not found" (no such name), "name has no address", "name server failed" (an error or malformed
--- response), [`Poll.TIMEOUT`], "interrupted" (an open [`Signal.guard`] caught a signal), or the system message (such
--- as "Connection refused" when every server refuses). Fails with "Invalid argument" if `name` is empty, over 254
--- bytes, or contains a NUL or "%", or if the resolver refuses `servers` or `hosts_file`. In a [`Poll.run`] task, the
--- lookup waits through the run so only that task waits. Cancelling the task ends the lookup and fails with
--- "cancelled". Outside a task, the call holds the thread until it returns. Raises if `timeout_ns` is out of range,
--- `servers` is empty, a server port is outside 1 to 65535, a link-local server lacks an interface, or `interface` is
--- not an interface name or is set on a non-link-local server. A link-local server whose interface is missing on the
--- host, or cannot be queried (such as under a promises filter), is skipped. If no other server remains, the lookup
--- fails. The [`Failure`]'s kind is "timeout" for [`Poll.TIMEOUT`], "cancelled" for "interrupted" and "cancelled",
--- "system" (with the errno) for system messages and "Invalid argument", and "other" otherwise.
function Net.resolve(name: string, opts?: Net.ResolveOptions): ({Net.Resolved}) | (nil, Failure)
  opts = opts or {}
  Poll.checked_ns(opts.timeout_ns, "net", "timeout_ns", 2)
  local servers, refused = server_list(opts.servers, 2)
  if servers == nil then return nil, refused end
  return Resolver.addresses(name, { timeout_ns = opts.timeout_ns, servers = if servers ~= false then servers else nil end, hosts = opts.hosts_file,
    complete = opts.complete })
end

--- Looks up the records of type `record_type` for `name`, as [`Net.resolve`] does for addresses: through the system's
--- resolver configuration or `servers`, in one internet-class query. Returns the matching records from the answer,
--- decoded by
--- [`cosmic.dns`]: each has the field of its type, as `srv`, `txt`, `mx`,
--- `caa` or `svcb`, or only `rdata` for a type [`cosmic.dns`] does not read. [`Dns.ANY`] returns every record in the
--- answer. Each record's `name` is the name that owns it, so when `name` is an alias, it is the target name. Records
--- stay in answer order. An SRV or MX caller sorts them by priority and weight, or by preference. Record lookups
--- ignore the hosts file and nsswitch.conf host rules.
---
---     local found = assert(Net.lookup("_imaps._tcp.example.com", Dns.SRV))
---     for _, record in ipairs(found) do
---       local srv = record.srv
---       if srv ~= nil then print(srv.target, srv.port) end
---     end
---
--- Fails like [`Net.resolve`], with two differences. When the name has no record of `record_type` (or only an alias
--- to one with none), it fails with "name has no record of that type" instead of "name has no address". It also fails
--- with "name server failed" when [`Dns.decode`] cannot read the response as a DNS message. Raises if `record_type`
--- is outside 1 to 65535 or if `opts` has options [`Net.resolve`] refuses.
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

--- Returns the system's DNS servers from the resolver configuration (resolv.conf), each at port 53, in the form
--- [`ResolveOptions.servers`] accepts. If none are configured, returns the resolver's default, 127.0.0.1. A
--- link-local server with an interface (`fe80::1%eth0`) sets [`cosmic.net.Endpoint.interface`]. A link-local server
--- without an interface is omitted because it can only be reached on an interface.
---
---     local servers = assert(Net.nameservers())
---     local found = assert(Net.resolve("localhost", { servers = servers }))
function Net.nameservers(): ({Net.Endpoint}) | (nil, Failure)
  return Resolver.nameservers()
end

--- Returns `ns` in seconds, rounded up, or nil if `ns` is nil. Raises at `level`, naming `field`, if `ns` is not an
--- integer from 0 to 32767 seconds.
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

--- Returns which field of `opts` (`mode` or `stale`) is invalid and what it must be, or "" and "" if both are valid.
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

--- Returns a hint explaining why a unix listener failed on an existing file (`ENOTSOCK` or `EADDRINUSE`), and how
--- `stale` applies. Returns "" for any other `errno`.
local function taken_hint(errno: integer, replace: boolean): string
  if errno == raw.ENOTSOCK then
    return " (the file there is not a socket file: stale = \"replace\" removes only a socket file with no listening server)"
  end
  if errno ~= raw.EADDRINUSE then return "" end
  if replace then return " (a server is listening there, or the file changed during the check)" end
  return " (a file is there: stale = \"replace\" replaces a socket file with no listening server)"
end

--- How long a listener replacing a stale socket waits for another listener doing the same in that directory. This is
--- much longer than bind and listen take, yet short enough that a process holding the lock (as any reader of /tmp
--- can) only delays startup.
local REPLACE_WAIT_NS <const> = Clock.seconds(5)

--- A directory's lock ([`sys.flock`]), let go as it closes.
local class DirectoryLock
  --- The open directory descriptor, or -1 if none is open.
  mut fd: integer

  function __close(self)
    if self.fd >= 0 then local _, _ = sys.close(self.fd) end
  end

  --- Locks the directory of `path` to serialize stale-socket replacement. Returns true once locked, or if the
  --- directory cannot be locked or stays locked for [`REPLACE_WAIT_NS`]. Returns nil and a Failure if the wait is
  --- cancelled or, outside a task, interrupted by a signal caught by the innermost [`Signal.guard`].
  function hold(self, path: string): (true) | (nil, Failure)
    -- Appending "/." rejects non-directories instead of opening them.
    local fd, _ = sys.open(Fs.dirname(path) .. "/.", sys.O_RDONLY)
    if fd == nil then return true end
    self.fd = fd
    local deadline = Clock.monotonic_ns() + REPLACE_WAIT_NS
    while true do
      -- Poll instead of blocking so other tasks in the run are not held up.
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

--- Opens a unix listener in a web page, where the socket file is a plain file that names a port of the page's loopback.
local function listening_at(path: string, backlog: integer, opts: Net.ListenOptions, replace: boolean): (Opened) | (nil, Failure)
  -- From the root, as the program can go to another directory before it closes the listener.
  local whole = if path:sub(1, 1) == "/" then path else assert(sys.getcwd()) .. "/" .. path end
  local fd, port = Pages.listen_at(whole, backlog, opts.mode)
  if fd == nil and port.errno == sys.EEXIST then
    local errno = raw.EADDRINUSE
    if replace then
      local held, other = Pages.port_at(whole)
      if held == nil then
        errno = other
      else
        -- A port that is free has no listener.
        local free, _ = Pages.listen("127.0.0.1", held, 1)
        if free ~= nil then
          local _, _ = sys.close(free)
          Pages.forget(whole, held)
          fd, port = Pages.listen_at(whole, backlog, opts.mode)
        end
      end
    end
    if fd == nil then
      return nil, Failure.within(refusal(errno, Failure.system(errno).message .. taken_hint(errno, replace)), path)
    end
  end
  if fd == nil then return nil, Failure.within(port, path) end
  return { listener = { address = Net.unix(whole), socket = nil, fd = fd, port = port, open = true, limit = opts.timeout_ns }, fd = fd }
end

--- Returns `address` as the system has it: a program finds a socket by its own names ([`Mounts.first_name`]). To
--- `listen`, a link at the end stays: the system refuses it, and a service does not take the place of what the link leads to.
local function of_system(address: Net.Address, listen: boolean): Net.Address
  local path = address.path
  if path == nil or Mounts.now == nil then return address end
  local whole = if path:sub(1, 1) == "/" then path else assert(sys.getcwd()) .. "/" .. path end
  local real = Mounts.first_name(whole)
  if listen and real ~= whole then
    local st, _ = sys.lstat(whole)
    local above, name = whole:match("^(.*)/([^/]+)$")
    if st ~= nil and st.kind == "link" and above ~= nil and name ~= nil then
      real = Mounts.first_name(if above == "" then "/" else above end) .. "/" .. name
    end
  end
  -- The path that the program gave can be much shorter.
  return if real == whole then address else Net.unix(real) end
end

--- Opens a listener like [`Net.listen`] and returns it with its descriptor, or nil and a Failure carrying the failing
--- syscall's errno. Raises at `level` above its caller.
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
    return { listener = { address = Net.tcp(host, port), socket = nil, fd = fd, port = port, open = true, limit = opts.timeout_ns }, fd = fd }
  end
  local replace = opts.stale == "replace"
  local lock <close>: DirectoryLock = { fd = -1 }
  local path = address.path
  if replace and path ~= nil then
    local held, why = lock:hold(path)
    if not held then return nil, Failure.within(why, path) end
  end
  if path ~= nil and Wasm.here then return listening_at(path, backlog, opts, replace) end
  local socket, trouble, errno = raw.listen(of_system(address, true), backlog, opts.mode, replace)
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

--- Listens at `address`. A unix listener creates its socket file and fails if the path already exists (including a
--- socket file left by a listener that did not close) rather than taking the path from whatever holds it. A TCP
--- listener fails with "Address in use" if another listener holds the port. Its `address` holds the bound port. In a
--- web page, both kinds are for the page and its other programs alone: a TCP listener binds only to loopback, and the socket
--- file of a unix listener is a plain file that says where it listens.
---
--- A unix path too long to bind as a whole is bound from its directory. This raises if the process cannot return to
--- its working directory afterward. With `opts.stale` set to "replace", a socket file with no listening server is
--- removed first, which may wait for another starter (see [`Net.Stale`]). With `opts.mode`, the socket file's
--- permission bits are set before listening.
---
--- A failure from a system call keeps its errno, which [`sys.errno_name`] names: EADDRNOTAVAIL for an address no
--- interface has, or EAFNOSUPPORT for IPv6 when the kernel disables it. Raises if `address` is not a valid
--- [`Net.Address`] (such as an empty unix path or a TCP port past 65535), if `backlog` is below 1, if `mode` is past
--- 0x1ff, or if `stale` is not a [`Net.Stale`].
function Net.listen(address: Net.Address, opts?: Net.ListenOptions): (Net.Listener) | (nil, Failure)
  local opened, why = listening(address, opts or {}, 2)
  if opened == nil then return nil, why end
  return opened.listener
end

--- Binds a UDP socket at `address`, which must be a [`Net.udp`] address. Port 0 lets the kernel choose a port, which
--- the socket's `address` then holds. Host "0.0.0.0" or "::" receives datagrams on all addresses of the machine.
--- Returns nil and a Failure if binding fails, such as when the port is in use or the host is not a numeric address.
--- With `shared`, binding succeeds even if other `shared` sockets already use the port ([`DatagramOptions.shared`]).
--- Raises if `address` is not UDP, if its port is past 65535, or if `timeout_ns` is invalid.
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

--- Returns the machine's network interfaces in system order, each listed once with all of its IPv4 and IPv6
--- addresses. Use this to pick `via` for a multicast call. An interface with no addresses is still listed. Returns
--- nil and a Failure if the system cannot provide the list.
---
--- On Linux, this queries a netlink socket, which a sandbox ([`cosmic.sandbox`]) permits only when IPv4 and IPv6
--- sockets are allowed. The call fails in a sandbox without them. A sandbox with network access runs in its own
--- network namespace and lists that namespace's interfaces, not the machine's.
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

--- Returns a listener for a listening TCP socket this process already holds. The socket may be inherited or received
--- over a Unix socket with `sendfds`/`recvfds`. It copies `fd`, so closing the listener leaves `fd` open for its
--- holder to close. The listener behaves like one [`Net.listen`] returns: `address` is the socket's own, and
--- `accept`, [`set_timeout`] and `close` work the same. Every listener here is nonblocking. Because the copy shares
--- `fd`'s open file description, adopting `fd` makes it nonblocking for every holder. Returns nil and a Failure
--- naming `fd` if `fd` is not a listening IPv4 or IPv6 stream socket. This includes a file, a pipe, a datagram or
--- unconnected socket, or a unix listener. Raises if the runtime retains `fd`, `fd` is not an integer from 0, or
--- `timeout_ns` is invalid for a wait.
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

--- Receives the two TCP listeners from the receiving end of a sandbox's relay `channel`, in the order the child bound
--- and sent them from its network namespace. Each socket is adopted as in [`Net.listener_from`] with `opts`, and the
--- received descriptors are closed. Returns the listeners, or nil and a Failure if `channel` does not carry two
--- listening TCP sockets. Leaves `channel` open for the caller to close.
---
--- The child sends both descriptors in one message before running its program, so once startup returns, the
--- descriptors are already waiting and this call does not block. Raises if `timeout_ns` is invalid.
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

--- A connection during its handshake. Closing this object closes the connection unless [`Securing.done`] was called.
local class Securing
  mut conn?: Net.Conn

  --- Marks the handshake complete and transfers ownership of the connection to the caller.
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
    local to = "tcp:" .. named(address)
    local by_path: string? = nil
    if address.kind == "unix" then
      -- The host does not know this program's directory.
      local path = named(address)
      local port, _ = Pages.port_at(path)
      by_path = "unix:" .. Mounts.first_name(if path:sub(1, 1) == "/" then path else assert(sys.getcwd()) .. "/" .. path end)
      to = if port ~= nil then "tcp:127.0.0.1:" .. tostring(port) else by_path end
    end
    local made, why = Pages.connect(to, timeout_ns, timeout_ns)
    if made == nil and why.errno == sys.EACCES and by_path ~= nil and by_path ~= to then
      -- The host gives a program under a new root the socket, and not the port of any.
      made, why = Pages.connect(by_path, timeout_ns, timeout_ns)
    end
    if made == nil then
      return nil, if address.kind == "unix" then Failure.within(why, named(address)) else why end
    end
    conn = made
  else
    local attempt = connection(of_system(address, false), timeout_ns, keepalive)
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

--- Connects to `address`. A unix connection fails with "No such file or directory" if the socket file does not exist,
--- "Connection refused" if nothing listens there, and fails immediately if the listener's backlog is full (see
--- [`ConnectOptions.timeout_ns`]). A TCP connection waits to connect and fails with "Connection refused" if nothing
--- listens at the port. If a TCP listener's backlog is full, the connection waits or is reset during or just after
--- connecting if the kernel replies (see [`ConnectOptions.timeout_ns`]).
---
--- A unix path too long to connect to as a whole is connected to from its directory. This raises if the process
--- cannot return to its working directory afterward. Raises if `address` is not a valid [`Net.Address`].
---
--- With `opts.tls`, the connection is returned after the TLS handshake completes and verifies the server. If the
--- handshake fails, the connection is closed and the Failure is returned. A failure keeps the errno of the system
--- call that refused the connection ([`sys.ECONNREFUSED`]) or broke the handshake. Its kind is "timeout" if
--- `opts.timeout_ns` or the system connect timeout ([`sys.ETIMEDOUT`]) expires.
---
--- In a web page, the page makes the connection and a unix path connects to the program that listens there, or to what
--- the page offers there. This program still performs TLS.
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

--- RFC 8305's Resolution Delay: how long IPv4 addresses wait for IPv6 addresses from an ongoing lookup.
local RESOLUTION_DELAY_NS <const> = Clock.ms(50)

--- The variables that can name the proxy of a dial, as [`cosmic.http.proxy`] reads them for https. That module is loaded only
--- if one is set.
local PROXY_VARIABLES <const>: {string} = { "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }

--- Maximum concurrent attempts for one dial, capping the descriptors held when many addresses do not respond. At this
--- limit, the next attempt starts once the oldest has waited [`ATTEMPT_LEAST_NS`] and replaces it.
local ATTEMPTS_MOST <const> = 8

--- Minimum time an attempt waits before another replaces it: longer than the second before a lost SYN is sent again.
local ATTEMPT_LEAST_NS <const> = Clock.seconds(2)

--- Addresses a dial has yet to try, ordered per RFC 8305 (section 4). Families alternate, keeping each family's given
--- order, so an unresponsive family costs one attempt delay instead of a timeout.
local class Untried
  four: mut {string}
  six: mut {string}
  --- Whether the next address is IPv6, if any remains.
  mut six_next: boolean
  --- How many were taken.
  mut taken: integer
  --- The lookup that may find more, nil once it has ended.
  mut asking?: Resolver.Lookup
  --- Time when IPv4 addresses start without waiting for pending IPv6 addresses, or 0 for no wait.
  mut four_at: integer
  --- Returns why an address cannot be dialed, or "" if it is allowed; nil allows any address.
  mut barred?: function(address: string): string

  function __close(self)
    local asking = self.asking
    self.asking = nil
    if asking ~= nil then asking:__close() end
  end

  --- Returns how many addresses are left.
  function count(self): integer
    return #self.four + #self.six
  end

  --- Adds newly found addresses from the lookup and finishes with it once it ends.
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

  --- Prepends `addresses` (none known to fail) ahead of the remaining addresses, with the first address's family
  --- tried next.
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

--- Creates an untried set from `addresses`, with none tried yet and the first address's family first.
local function untried(addresses: {string}): Untried
  local all: Untried = { four = {}, six = {}, six_next = false, taken = 0, asking = nil, four_at = 0, barred = nil }
  all:restore(addresses)
  return all
end

--- Sockets a race is connecting, with each socket's host and attempt order. Closing the race closes every socket
--- except the winner.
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

--- Result of a connection race: a connected socket, or nil if none connected.
local record Raced
  socket?: raw_socket.Socket
  --- The address `socket` reached.
  host?: string
  --- Why there is no socket, or why other addresses failed when a socket won. Empty if no other address failed or
  --- none were left to try.
  trouble: string
  --- The kind of the last failure, where there is no socket.
  kind?: Failure.Kind
  --- The errno of the last failed address, or 0 if no system call refused it or the lookup failed. Only set when the
  --- kind is neither "timeout" nor "cancelled".
  errno?: integer
end

--- Rewrites a lookup failure `why` for a dial, dropping its errno so it does not look like a response from the
--- unreachable host. System call errors here come from the name server and are wrapped to say so. EINVAL (invalid
--- lookup input such as `host`) and ENOMEM (this process) keep their message as is.
local function unasked(why: Failure): Failure
  if why.errno == 0 then return why end
  if why.errno == raw.EINVAL or why.errno == sys.ENOMEM then return Failure.new(why.message) end
  return Failure.new("the name server could not be queried (" .. why.message .. ")")
end

--- Connects to `port` across the addresses in `left` using RFC 8305's Happy Eyeballs. The next attempt starts after
--- `delay_ns` with no connection or when an attempt fails, with at most [`ATTEMPTS_MOST`] concurrent attempts until
--- one connects or `deadline` (a monotonic time, or nil for none) passes. Addresses found by `left`'s lookup join the
--- race. Losing sockets are closed, and attempts cut short by a win are put back in `left`. If several connect in one
--- wait, the earliest started wins.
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
    -- If every address has failed, report that reason even after the deadline and whether or not the lookup has
    -- ended.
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
        -- A timeout with time remaining was the attempt delay. The loop starts the next attempt or finds the deadline
        -- passed.
        if why.kind ~= "timeout" then return { trouble = why.message, kind = why.kind } end
      else
        -- The earliest started connection wins. Failed attempts are removed from last to first so earlier indices
        -- stay valid.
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

--- Returns why `opts` has a value [`Net.dial`] cannot accept, naming the field, or "" if valid.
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
  -- Another type would skip the check silently.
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

--- Returns the addresses [`Net.dial`] races for `host`: those from `opts`, or those found (and still being found) by
--- a lookup bounded by `budget` nanoseconds. Returns nil and a failure if `opts` asks for a complete lookup and that
--- lookup fails.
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

--- Returns a function that explains why an address is not public, or "" if it is, using the sandbox relay's refused
--- classes and this machine's addresses.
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
  -- The failure of the last handshake, returned by the dial if no address remains after it.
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
    -- What a peer reports about itself, especially a certificate that fails verification, counts as the host's
    -- response, so no other address is tried.
    if not unanswered or (left:count() == 0 and left.asking == nil) or Clock.left(deadline) == 0 then
      return nil, unsecured
    end
    lost[#lost + 1] = reached .. ": " .. why.message
  end
end

--- Puts `conn`, which something else than this program made for a dial of `host`, under the TLS of `opts`, if it has any.
local function secured_as_asked(conn: Net.Conn, host: string, port: integer, opts: Net.DialOptions, deadline: integer?): (Net.Conn) | (nil, Failure)
  local client = opts.tls
  if client == nil then return conn end
  local timeout_ns = opts.timeout_ns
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

--- Returns the first connection that `reach` makes to one of the addresses of `opts`, or to `host` if it has none, each in its
--- share of the time left, under the TLS of `opts`. Returns false once `reach` does.
local function dialing_in_turn(host: string, port: integer, opts: Net.DialOptions,
                               reach: function(address: string, within_ns: integer?): (Net.Conn | false) | (nil, Failure)): (Net.Conn | false) | (nil, Failure)
  local deadline = Clock.deadline(opts.connect_ns or opts.timeout_ns)
  local lost: Failure? = nil
  local addresses = opts.addresses or { host }
  for i, address in ipairs(addresses) do
    -- One that does not answer leaves time for those after it.
    local left = Clock.left(deadline)
    local conn, why = reach(address, if left ~= nil then left // (#addresses - i + 1) else nil end)
    if conn == false then return false end
    if conn ~= nil then
      conn:set_timeout(opts.timeout_ns)
      return secured_as_asked(conn, host, port, opts, deadline)
    end
    lost = why
    if why.kind == "cancelled" or Clock.left(deadline) == 0 then break end
  end
  return nil, Failure.within(lost!, Ip.authority(host, port))
end

--- [`Net.dial`] by the files that another program serves at `/net`. Returns false if there are none, if this program makes
--- such files itself, or if this computer or its link owns `host`, so that no network of that program takes it.
local function dialing_by_files(host: string, port: integer, opts: Net.DialOptions): (Net.Conn | false) | (nil, Failure)
  local mounted = Mounts.now
  if mounted == nil or opts.direct == true or Mounts.makes_net or not mounted.elsewhere("/net/tcp/clone") then
    return false
  end
  -- Few programs need these.
  local MountedNet = require("internal.cosmic.mounted_net")
  if MountedNet.is_own(host) then return false end
  if opts.public_only == true then
    return nil, Failure.new(Ip.authority(host, port) .. ": opts.public_only does not work with the files of /net, where another program looks names up")
  end
  return dialing_in_turn(host, port, opts, function(address: string, within_ns: integer?): (Net.Conn | false) | (nil, Failure)
    return MountedNet.dial(Net.connect, address, port, within_ns, opts.timeout_ns)
  end)
end

--- [`Net.dial`] through the proxy that the environment names for an https request to `host`. Returns false if it names none,
--- or if this computer or its link owns `host`.
local function dialing_by_proxy(host: string, port: integer, opts: Net.DialOptions): (Net.Conn | false) | (nil, Failure)
  if opts.proxy == false then return false end
  local is_set = false
  for _, name in ipairs(PROXY_VARIABLES) do
    is_set = is_set or (Env.get(name) or "") ~= ""
  end
  if not is_set then return false end
  -- Few programs need these.
  if require("internal.cosmic.mounted_net").is_own(host) then return false end
  local Proxy = require("cosmic.http.proxy")
  local proxy, unread = Proxy.of("https", host)
  if proxy == nil then
    if unread == "" then return false end
    return nil, Failure.new(Ip.authority(host, port) .. ": " .. unread)
  end
  if opts.public_only == true then
    return nil, Failure.new(("%s: opts.public_only does not work through the proxy that %s names, which looks names up itself: name the host in no_proxy to go to it directly"):format(
      Ip.authority(host, port), proxy.variable))
  end
  local function dial(to: string, at: integer, client?: Tls.Client, by?: integer): (Net.Conn) | (nil, Failure)
    return Net.dial(to, at, { connect_ns = Clock.left(by), tls = client, direct = opts.direct, proxy = false })
  end
  return dialing_in_turn(host, port, opts, function(address: string, within_ns: integer?): (Net.Conn | false) | (nil, Failure)
    return Proxy.reach(proxy, address, port, dial, Clock.deadline(within_ns))
  end)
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
  return secured_as_asked(conn, host, port, opts, deadline)
end

--- Connects to TCP `port` at `host` (a name or numeric address) using RFC 8305's Happy Eyeballs. It looks up the name
--- with [`Net.resolve`] and alternates IPv6 and IPv4 addresses (or starts with the first address's family for
--- `opts.addresses`). Each attempt starts 250 ms ([`DialOptions.attempt_delay_ns`]) after the previous one, or
--- immediately when the previous one fails. Pending attempts race until one connects, and the rest are closed. A host
--- with broken IPv6, or an unresponsive first address, costs one attempt delay instead of a full timeout. At most 8
--- attempts wait at once; past that limit, the next address waits until the oldest has had 2 seconds, then replaces
--- it. With `opts.tls`, the winning connection is secured like [`Net.connect`] against `opts.server_name` or `host`.
--- If the server closes or resets the connection during the handshake, or `opts.timeout_ns` ends the handshake, the
--- dial races the remaining addresses while `opts.connect_ns` (or `opts.timeout_ns`) remains. Any other handshake
--- failure, especially a certificate that does not verify, ends the dial. The race starts before the lookup finishes:
--- with the first IPv6 address, or 50 ms after IPv4 addresses arrive if IPv6 is still pending (RFC 8305's Resolution
--- Delay). Addresses found later join the race. A name tried under search domains first, or a lookup with
--- [`ResolveOptions.complete`], waits for the full lookup.
---
--- Fails with a [`Failure`] whose message starts with `host:port`. Its kind is "timeout" when `opts.timeout_ns` or
--- `opts.connect_ns` passes, or "cancelled" in a cancelled task or outside a task when the innermost [`Signal.guard`]
--- catches a signal ("interrupted"). Otherwise, the message lists why each address failed in the order tried, with
--- the last address's errno: [`sys.ECONNREFUSED`], [`sys.ETIMEDOUT`] (also kind "timeout" when connecting), or 0 if
--- no system call refused that address or broke its handshake, or if the lookup failed before reaching any address.
--- Raises if `host` is not a non-empty string, the port is outside 1 to 65535, `attempt_delay_ns` is out of range, or
--- an entry in `opts.addresses` is not numeric.
---
--- In a web page, the page makes the connection: it looks up `host`, tries `opts.addresses` in order, and ignores
--- `opts.resolve`. TLS still runs in this program. `opts.public_only` fails in a page because the page does not
--- report addresses.
---
--- If another program serves the files of [`cosmic.net.srv`] at `/net`, that program makes the connection, by its own
--- networks: it looks up `host` and ignores `opts.resolve` and `opts.attempt_delay_ns`, and `opts.addresses` are tried in
--- order, each in its share of the time left. TLS runs in this program, and `opts.public_only` fails. `localhost` and a loopback, link-local or unspecified
--- address are this computer's own, and are dialed directly. `opts.direct` dials each host so, and so does a
--- program that makes such files itself.
---
--- Otherwise, if the environment names a proxy for https (`https_proxy` or `all_proxy`, unless `no_proxy` has `host`), the
--- connection goes through that proxy, by CONNECT or SOCKS5, as [`cosmic.http`] does for an https URL. The proxy looks up
--- `host`, so `opts.resolve` and `opts.attempt_delay_ns` are ignored and `opts.public_only` fails. The proxy is asked for each
--- of `opts.addresses` in order, where 127.0.0.1 is the proxy's own computer. If `host` is `localhost` or a loopback, link-local
--- or unspecified address, it is dialed directly. The `peer` of the connection is the proxy. If the proxy is not reached or refuses,
--- the failure names it and its variable, with the errno EACCES if the proxy forbids the host (403). `opts.proxy = false` uses no proxy.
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
  local made, why = dialing_by_files(host, port, o)
  if made == false then made, why = dialing_by_proxy(host, port, o) end
  if made == nil then return nil, why end
  if made ~= false then return made end
  if Wasm.here then return dialing_in_page(host, port, o) end
  return dialing(host, port, o)
end

--- Raises for the spec's `field`, at the caller of [`Net.serve`].
local function spec_error(field: string, wanted: string): never
  error("net: spec." .. field .. " must be " .. wanted, 4)
end

--- Raises with the field name if `spec` holds a value the server cannot accept.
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

--- A listener and its active accept task, if any. There is no task when the server is at its connection limit or
--- stopping.
local record Accepting
  mut listener: Net.Acceptor
  --- The socket's descriptor, or -1 for a listener from [`Net.ServeSpec.listening`], which uses its own `accept`.
  mut fd: integer
  --- Whether it serves in the clear: one of [`Net.ServeSpec.clear`].
  clear: boolean
  mut task?: Poll.Task
  --- The errno of the last failed accept, reported once until another accept returns, or 0 after a successful accept.
  mut failing: integer
  --- Set once accept fails as permanently closed ([`Failure.closed`]); no further accepts run on this listener.
  mut shut?: string
end

--- A server's state for the length of its run. Closing it closes every listener and connection, so if [`on_ready`] or
--- [`on_error`] raises, no socket file is left behind and no connection for an unstarted task stays open.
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
  --- Loads certificates for `spec.tls` if none are loaded, then renews them.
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
    -- Closed so any caught signal is delivered as it would be without the server's guard. This runs when the run
    -- raises, or after `serving` has closed or released the guard, when closing again does nothing.
    if guard ~= nil then local _, _ = guard:close() end
  end
end

--- How long a listener waits after an accept fails (for example, out of descriptors) before trying again. This keeps
--- a lasting failure from being retried and reported without pause.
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
    -- With no timeout, a peer that never finishes its hello would hold the connection forever, so the handshake runs
    -- first under its own deadline. A failed handshake is served and its first read fails. One that times out is
    -- closed.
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
    -- [`Poll.spawn`] does not run the task until the caller waits, after `task` is set.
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
        -- The handshake waits for the connection's first read, as a TLS listener's socket does.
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
    -- Full: once a connection arrives, the protocol may close an idle one. If a connection closes meanwhile, there is
    -- room and accepting continues.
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

--- Kills `task` where it waits. If a `<close>` handler in `task` raises, the error is reported without a stack trace
--- because the handler ran while the coroutine was closing, past any error handler that could trace it.
local function kill(s: Serving, task: Poll.Task)
  local killed, trouble: boolean, any = pcall(function() task:kill() end)
  if not killed then report(s, tostring(trouble)) end
end

--- Waits for every open connection to finish, and then for the renewer that `stop` cancelled. Once `grace_ns` passes
--- or a signal ends the grace period, any remaining connections are closed and their tasks are killed where they
--- wait. The renewer ends here, before the server's signal guard does. If the renewer's source (for example, a child
--- it runs) holds a signal guard in the same task, closing that guard after the server's guard would deliver the
--- signal again.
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
    -- Close the connection before killing the task so a `<close>` handler that reads or writes it fails at once
    -- instead of waiting. Cleanup also happens here because a killed task does not resume to run what
    -- [`Accepts.serve`] does after the protocol returns. `left` was listed from `s.conns` above; only a task's own
    -- exit or this loop removes its entry.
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

--- Prefix passed to `on_error` before the reason, while the server has no certificate and retries.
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
    -- Spawned here instead of in `stop`, because `stop` may be called from a coroutine a task created, where
    -- Poll.spawn raises. Running `on_stop` in its own task keeps the watcher free to cancel a wait `on_stop` makes on
    -- a second signal. It also prevents anything `on_stop` raises from being treated as the failure of a connection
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
  -- Released when a signal stopped the server, since the server has acted on it. Closed otherwise, so a signal caught
  -- during a drain that `stop` began is delivered as it would be without this guard.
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

--- Serves `spec.serve` on each listener in `spec.listeners`, with each connection in its own task inside a
--- [`Poll.run`] of its own. Because it runs its own [`Poll.run`], it cannot be called from a task in another run.
---
--- Returns true once [`Server.stop`] or a signal stops the server and every task in the run has ended, including each
--- connection and any task spawned by [`Net.ServeSpec.on_ready`] or [`Net.ServeSpec.on_stop`].
---
--- Returns nil and a Failure in these cases:
--- - [`Net.ServeSpec.on_start`] returns a Failure (nothing else is called).
--- - A listener cannot listen (returning the Failure from [`Net.listen`] with its errno kept) or the signal guard
---   cannot be opened (only [`Net.ServeSpec.on_start`] is called).
--- - The first load of `spec.tls` fails for good ([`Net.ServeSpec.on_listen`] has been called, and `clear` has served
---   meanwhile).
--- - Every listener closes for good after serving (an accept fails with [`Failure.closed`], as a
---   [`cosmic.net.passage`] listener does once its starter closes it). Each is reported once, and the server stops as
---   `stop` stops it.
--- - The signal guard cannot restore the dispositions it found.
---
--- If [`Net.ServeSpec.on_ready`] or [`Net.ServeSpec.on_error`] raises, Net.serve closes every listener and connection
--- and raises it.
---
--- One connection's failure is isolated: what its protocol raises is passed to [`Net.ServeSpec.on_error`], the
--- connection is closed, and the remaining connections keep running. A connection still open `grace_ns` after the
--- stop is closed, and its task is killed where it waits ([`Poll.Task.kill`]). The protocol is not resumed, but its
--- `<close>` variables are closed. Inside those `<close>` handlers, a read or write on the connection fails at once,
--- any other wait raises, and anything a handler raises is reported the same way, without a stack trace.
---
--- A protocol that loops without waiting cannot be killed. Examples include calling read after "net: the connection
--- is closed" (which fails without waiting) or computing without end. Such a protocol holds the thread, blocking
--- every task in the run and Net.serve's return, until it waits.
---
--- SIGHUP, SIGINT, and SIGTERM stop the server as [`Server.stop`] does. The server holds a [`Signal.guard`] for its
--- run, and the first of these signals stops it. A second signal during the drain ends `grace_ns` at once, killing
--- any open connections and any certificate load.
---
--- When a signal stops the server, the guard is released rather than closed, so Net.serve returns true without
--- delivering the signal again. A caller that wants to observe or exit on the signal holds its own [`Signal.guard`]
--- around the call, which sees the signal too. If the server did not stop on the signal (for example, a signal caught
--- during a drain that [`Server.stop`] began), closing the guard delivers the signal again as it would without the
--- guard. The same applies to a signal caught when a listener cannot listen, or when [`Net.ServeSpec.on_ready`] or
--- [`Net.ServeSpec.on_error`] raises.
---
--- A [`Child.run`] inside a protocol holds a guard inside the server's guard, so a signal ends its child as it would
--- anywhere, and a run started after the signal runs to completion. A wait that blocks the thread instead of waiting
--- through the run (`h:wait` on a child started by a protocol) reads the server's guard and ends on a signal.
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
        -- A task cannot kill another task while it is being killed or while the run closes its tasks. Cancelling ends
        -- the task at its next wait instead. If a kill raised an error from a handler, the task has already ended and
        -- cancelling does nothing.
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

--- Serves `serve` on a kernel-chosen TCP port on 127.0.0.1 while `body` runs. Calls `body` with the port, and runs
--- `serve` in its own task for each connection, closing the connection when `serve` returns. When `body` returns or
--- raises, the listener and every open connection close, and each connection's task is killed where it waits
--- ([`Poll.Task.kill`]). `serve` is responsible for ending any task it spawns.
---
---     Net.with_loopback(function(conn: Net.Conn)
---       for line in Stream.lines(conn):each() do assert(conn:write(line .. "\n")) end
---     end, function(port: integer)
---       local client <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
---       assert(client:write("hello\n"))
---       assert(Stream.lines(client):next() == "hello")
---     end)
---
--- `body` runs under [`Poll.within`]: in the calling task if a run is in progress, or in its own run otherwise. That
--- run ends once every task `body` spawned has ended. Connections are served only while `body` waits in the run (such
--- as a [`cosmic.net`] wait, [`Clock.sleep`], a join, or [`Http.get`]), so a call that blocks the thread never gets a
--- response.
---
--- Unlike [`Net.serve`], errors are not isolated. Any error raised by `serve` or by accepting a connection ends the
--- run. If `body` raises, the server stops first and the error is re-raised. If `body` returns normally, it raises
--- the message of the first error raised by a `<close>` handler in `serve` while its task was killed. It also raises
--- if the loopback cannot be listened on, or if called during a run outside a task's own coroutine. If the calling
--- task is killed while `body` waits, tasks cannot be killed from it; instead, each connection is closed and its task
--- is cancelled ([`Poll.Task.cancel`]) to end at its next wait.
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
