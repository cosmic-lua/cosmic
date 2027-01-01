/*
 * The socket table: the calls [`cosmic.net`] listens, accepts, connects,
 * sends and resolves names with, registered as the raw [`internal.cosmic.socket`]
 * module, which only that wrapper is handed. Every socket it makes is
 * closed on exec and nonblocking, so a caller waits on it through
 * [`Poll.wait`], which a deadline and a [`Signal.guard`] end; reading is [`cosmic.sys`]'s `read`.
 * Each is returned as a `Socket` that owns its descriptor from the
 * moment it is made, so a raise before the caller has wrapped it --
 * memory running out -- leaks nothing: the collector closes it.
 *
 * An address is a table whose `kind` says how the rest of it is read,
 * so a kind of socket is one more branch where an address becomes a
 * `sockaddr`, not a call of its own.
 *
 * The grammar and the two shapes are core/syscalls.h's: each entry is a
 * LuaCATS annotation block followed by COSMIC_SYSCALL naming it, which
 * [`internal/build/gen_syscalls.tl`] turns into the declaration of
 * [`internal.cosmic.socket`].
 */

#ifndef COSMIC_SOCKET_H
#define COSMIC_SOCKET_H

#include <sys/socket.h>

#include "lua.h"
#include "syscalls.h"

/* How long a TCP connection is quiet before its first keepalive probe,
 * and how long between probes, in seconds, and how many go unanswered
 * before it fails: every TCP socket the table makes starts
 * with these, so a connection whose peer vanished without a FIN or RST
 * ends in 10 minutes, as a [`cosmic.netstack`] one does. */
#define COSMIC_KEEPALIVE_SECONDS 60
#define COSMIC_KEEPALIVE_PROBES 9
/* The longest either span may be: Linux's bound (MAX_TCP_KEEPIDLE). */
#define COSMIC_KEEPALIVE_SECONDS_MAX 32767

/* Opens the table as the raw [`internal.cosmic.socket`] module. */
int cosmic_open_socket (lua_State *L);

/* The room [`cosmic_send_rights`] needs to send `count` descriptors: a
 * type, for a variable of the caller's. */
#define COSMIC_RIGHTS_ROOM(count) \
  union { \
    struct cmsghdr alignment; \
    unsigned char bytes[CMSG_SPACE((count) * sizeof(int))]; \
  }

/* Sends copies of the `count` descriptors `fds`, 1 at least, through
 * `room`, a [`COSMIC_RIGHTS_ROOM`] for as many or more,
 * over the Unix stream socket `channel`, as one NUL marker byte with
 * SCM_RIGHTS: 0, or the errno that refused it, EPROTO where the marker
 * was not sent whole. A peer gone fails EPIPE without SIGPIPE. Calls
 * nothing of Lua's, and only what a child between clone and exec may. */
int cosmic_send_rights (int channel, const int *fds, size_t count, void *room);

#endif

/* Entries, as core/syscalls.h's are: X-macros core/socket.c expands
 * again into the table the module is opened with. */
#ifndef COSMIC_SYSCALL
#define COSMIC_SYSCALL(name, arity) int cosmic_sys_##name(lua_State *L)
#endif
#ifndef COSMIC_CONSTANT
#define COSMIC_CONSTANT(name)
#endif

/*
 * --- Where a socket is, read by its `kind`.
 * ---@class Address
 * ---@field kind string "unix", a socket file named by `path`, or "tcp", a TCP `port` of a `host`, or "udp", a datagram `port` of a `host`
 * ---@field path string|nil the socket file's path, for "unix": never empty in an address given to `listen` or `start`, and "" in one a socket bound nowhere is named by (an unbound client's own address, or its peer as an accepted end sees it); of any length a path may have, but the file's own name, past its last "/", at most `SOCKET_NAME_MAX` bytes (107 on Linux, 103 on macOS), which a longer one fails with ENAMETOOLONG rather than being cut short. A path past that bound whole is reached from its directory, so the kernel names that socket by the file's own name alone
 * ---@field host string|nil the host's numeric IPv4 or IPv6 address, for "tcp" and "udp": IPv4 is four decimal octets without leading zeroes, including an IPv6 dotted tail; a name is not looked up, nor an IPv6 scope read, and either fails with EINVAL, as a NUL in it does
 * ---@field port integer|nil the port, for "tcp" and "udp", from 0 to 65535: 0 to listen at a port the kernel chooses, which the listener's `address` then names
 * ---@field interface string|nil the interface an IPv6 address is reached on, by name or index, which `start` alone reads: a link-local address (fe80::/10) needs one. An address of another family fails with EINVAL, and an interface the system does not name with ENXIO
 */

/*
 * --- A socket this table made, which owns its descriptor, and a unix listener's socket file: `close`, `<close>` or the collector closes the descriptor and then removes the file while its name is still the file the listener made, so one that has taken the name since is left alone. A unix listener holds a second descriptor for its life, of the file's directory, which it removes the file from wherever the process has moved to and whatever the length of its path; the directory cannot be unmounted while it is held.
 * ---@class Socket: userdata
 * ---@field fd fun(self:Socket):integer the descriptor, for the calls that take one; raises once the socket is closed
 * ---@field close fun(self:Socket):boolean,string,integer closes it: true, or false, what went wrong and the error number, the descriptor closed even so; true again once closed
 * ---@field __close fun(self:Socket) closes it as `close` does, its failure ignored
 */

/*
 * --- A complete datagram and the numeric address it came from.
 * ---@class Packet
 * ---@field data string the complete datagram, possibly empty
 * ---@field address Address the sender's "udp" host and port
 * ---@field hops integer|nil the hops it arrived with, 0 to 255: the IPv4 TTL or IPv6 hop limit its last hop left it, nil where the system gave none. 255 says it came from the local link (no router passed it on), as RFC 6762 section 11 checks
 */

/*
 * --- Binds a UDP socket, nonblocking and closed on exec, to a numeric address. Port 0 takes one the kernel chooses. The returned Socket owns the descriptor before any further allocation. A `shared` one may be bound where other sockets are, each of them `shared` too (SO_REUSEADDR, and on Darwin SO_REUSEPORT, which it needs for two sockets at one address): every one that joined a group gets each datagram sent to it, and a datagram sent to the port alone goes to one of them, whichever the system picks. An `ipv6_only` one takes no IPv4 datagram (IPV6_V6ONLY), so an IPv4 socket may have the same port.
 * ---@param address Address a "udp" address, with numeric IPv4 or IPv6 host
 * ---@param shared? boolean whether other sockets may bind the same address and port
 * ---@param ipv6_only? boolean whether a socket of an IPv6 address leaves IPv4 out
 * ---@return Socket|nil socket the bound socket, or nil on failure
 * ---@return string error what went wrong, when socket is nil
 * ---@return integer errno the error number, when socket is nil
 */
COSMIC_SYSCALL(datagram, 3);

/*
 * --- Sends one complete UDP datagram, possibly empty, to a numeric address. No partial datagram is sent. Nothing is looked up.
 * ---@param fd integer the datagram descriptor
 * ---@param data string the datagram, at most 65535 bytes
 * ---@param address Address the destination's "udp" address
 * ---@return boolean ok false on failure: EAGAIN when nothing may be sent now
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(sendto, 3);

/*
 * --- Takes one complete UDP datagram, with its sender's numeric address. A datagram larger than max_bytes is consumed and refused with EMSGSIZE, never returned cut short. An allocation failure after receipt consumes it too. With `into`, a plain table such as a Packet an earlier call returned, its fields (and its address table's, made where it holds none) are written over and it is returned, so a reader of many datagrams makes no tables for each. On a failure it is left as it was.
 * ---@param fd integer the datagram descriptor
 * ---@param max_bytes integer the largest datagram to take, from 1 to 65535
 * ---@param into? Packet a packet to fill in place of a new one
 * ---@return Packet|nil packet the complete datagram, or nil on failure: EAGAIN when none is waiting
 * ---@return string error what went wrong, when packet is nil
 * ---@return integer errno the error number, when packet is nil
 */
COSMIC_SYSCALL(recvfrom, 3);

/*
 * --- Joins a datagram socket to a multicast group on one interface, or takes it out again (IP_ADD_MEMBERSHIP and IP_DROP_MEMBERSHIP, IPV6_JOIN_GROUP and IPV6_LEAVE_GROUP, chosen by the group's family). An IPv4 group's interface is named by one of its numeric IPv4 addresses and an IPv6 group's by its index; nil is the one the system chooses. An interface of the other form raises.
 * ---@param fd integer the datagram descriptor
 * ---@param group string the group's numeric IPv4 or IPv6 address
 * ---@param interface? string|integer the interface: an IPv4 address of it for an IPv4 group, its index for an IPv6 one
 * ---@param joined boolean true to join, false to leave
 * ---@return boolean ok false on failure: EINVAL for a group or an interface that is no numeric address, or no multicast group; EADDRINUSE for a group already joined there; EADDRNOTAVAIL for one left that was not joined; ENODEV or EADDRNOTAVAIL for no such interface
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(membership, 4);

/*
 * --- Sets the interface a datagram socket's multicast datagrams leave by (IP_MULTICAST_IF, IPV6_MULTICAST_IF, by the family the socket is bound in): one of its numeric IPv4 addresses for an IPv4 socket, its index for an IPv6 one, and nil for the one the system chooses. An interface of the other form raises.
 * ---@param fd integer the datagram descriptor
 * ---@param interface? string|integer the interface
 * ---@return boolean ok false on failure: EINVAL for an IPv4 interface that is no numeric IPv4 address, EADDRNOTAVAIL or ENODEV for no such interface
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(multicast_interface, 2);

/*
 * --- Sets how many hops a datagram socket's multicast datagrams live (IP_MULTICAST_TTL, IPV6_MULTICAST_HOPS): 1, the system's default, keeps them on the interface's own network, and 0 on the host.
 * ---@param fd integer the datagram descriptor
 * ---@param hops integer from 0 to 255
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(multicast_hops, 2);

/*
 * --- Sets whether the multicast datagrams a datagram socket sends are also delivered to the host's own members of the group, the sender included (IP_MULTICAST_LOOP, IPV6_MULTICAST_LOOP). The system's default is that they are.
 * ---@param fd integer the datagram descriptor
 * ---@param heard boolean whether the host's own members hear them
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(multicast_loop, 2);

/*
 * --- How a datagram socket sends to a multicast group, as the system holds it.
 * ---@class MulticastSettings
 * ---@field interface string|integer the interface its multicast leaves by: for an IPv4 socket an IPv4 address of it, "0.0.0.0" for the one the system chooses; for an IPv6 socket its index, 0 for the one the system chooses
 * ---@field hops integer how many hops its multicast datagrams live; -1 for an IPv6 socket never set, on a system that reports it so, meaning the route's own limit
 * ---@field loop boolean whether the host's own members hear them
 */

/*
 * --- Reads back what `multicast_interface`, `multicast_hops` and `multicast_loop` set (getsockopt of the same options).
 * ---@param fd integer the datagram descriptor
 * ---@return MulticastSettings|nil settings the three settings, or nil on failure
 * ---@return string error what went wrong, when settings is nil
 * ---@return integer errno the error number, when settings is nil
 */
COSMIC_SYSCALL(multicast_settings, 1);

/*
 * --- One entry of `getifaddrs(3)`: an interface, and one of its addresses where the entry holds an IPv4 or IPv6 one.
 * ---@class InterfaceEntry
 * ---@field name string the interface's name: "lo", "en0"
 * ---@field index integer the interface's index, from 1; 0 where the system names none, as for one removed since it was listed
 * ---@field up boolean whether the interface is up (IFF_UP)
 * ---@field loopback boolean whether it is a loopback interface (IFF_LOOPBACK)
 * ---@field multicast boolean whether it carries multicast (IFF_MULTICAST)
 * ---@field family string|nil "ipv4" or "ipv6", for an entry holding such an address; nil for any other (a link-layer address)
 * ---@field address string|nil that address in numeric form, as `inet_ntop` writes it, with no zone
 */

/*
 * --- The host's interfaces as `getifaddrs(3)` lists them, in its order: an entry for each address of each, so an interface is named once for each address it has. Linux's `getifaddrs` asks the kernel over a NETLINK_ROUTE socket, which a sandboxed process's filter allows only beside inet sockets and to a process that can change no network (core/promises.h's COSMIC_HELD_NETWORK): the call fails EPERM under any other. An address's entry on Linux may be named by a label, "eth0:1", whose `index` is its interface's.
 * ---@return {InterfaceEntry}|nil entries every entry, or nil on failure
 * ---@return string error what went wrong, when entries is nil
 * ---@return integer errno the error number, when entries is nil
 */
COSMIC_SYSCALL(interfaces, 0);

/*
 * --- Makes a stream socket listening at an address. A unix one is a new socket file, the socket's to remove: a path already there, a stale socket file included, fails with EADDRINUSE and is left alone, and one whose name another file has taken before it could be read back fails with EEXIST and is left to that file. A TCP one fails with EADDRINUSE on a port a listener holds; it takes one that only connections still hold, as in TIME_WAIT (SO_REUSEADDR). On macOS it does so at one address, and not at every address ("0.0.0.0", "::"), where it is refused until they end. A unix path too long to bind whole is bound from its directory, and raises where the process cannot return to its working directory after.
 * ---@param address Address where to listen
 * ---@param backlog integer how many connections may wait to be accepted, from 1
 * ---@param mode? integer a unix socket file's permission bits, from 0 to 0777, set between the bind and the listen, so no connection is made before they hold; nil leaves the umask's. Linux checks them at each connect (write permission); POSIX leaves that to the system, so a directory others cannot search is the guard that holds everywhere. A sandbox needs the `fattr` calls for it. A TCP one ignores it
 * ---@param replace? boolean whether a unix one takes the name of a stale socket file: where the bind finds a socket file at which nothing listens (a connect, made by its name from the directory the listener holds, is refused), it removes that file and binds once more, and reads its own file back once it listens. It fails with EADDRINUSE where the connect is not refused (a live server, which sees it end at once; on macOS one whose backlog is full is refused, and so reads as none, as a socket bound but not yet listening does everywhere), where the name became another file while it was asked, or where another took the name before this one listened; ENOTSOCK where the file is no socket file, a symlink included, which is never followed; and the connect's own errno otherwise (EACCES for a file whose bits refuse this user). Each file is left alone. A TCP one ignores it
 * ---@return Socket|nil socket the listening socket, or nil on failure
 * ---@return string error what went wrong, when socket is nil
 * ---@return integer errno the error number, when socket is nil
 */
COSMIC_SYSCALL(listen, 4);

/*
 * --- Takes the next connection waiting on a listening descriptor, as a socket of its own, closed on exec and nonblocking.
 * ---@param fd integer the listening descriptor
 * ---@return Socket|nil connection the connection's socket, or nil on failure: EAGAIN when none is waiting. A pending connection that failed before it was taken is passed over for the next.
 * ---@return string error what went wrong, when connection is nil
 * ---@return integer errno the error number, when connection is nil
 */
COSMIC_SYSCALL(accept, 1);

/*
 * --- Takes a copy of a listening TCP descriptor this process holds, as a socket of its own, closed on exec and nonblocking: one inherited, or received by `recvfds`. The original stays its holder's to close. Both share one open file description, so making the copy nonblocking makes the original so. It fails ENOTSOCK for a file, a pipe or any descriptor that is no socket, EBADF for one not open, EPROTOTYPE for a socket that is no stream, EINVAL for a stream socket that is not listening, and EAFNOSUPPORT for one listening on a unix socket file; the retained artifact descriptor itself raises (a copy of it, which is no retained descriptor, does not).
 * ---@param fd integer the listening descriptor
 * ---@return Socket|nil socket the copy, or nil on failure
 * ---@return string error what went wrong, when socket is nil
 * ---@return integer errno the error number, when socket is nil
 */
COSMIC_SYSCALL(adopt, 1);

/*
 * --- Takes a copy of a Unix stream descriptor this process holds, as a socket of its own, closed on exec and nonblocking, and on macOS kept from raising SIGPIPE (SO_NOSIGPIPE): one inherited, such as a channel a starting process handed its child. The original stays its holder's to close; making the copy nonblocking makes the original so. It fails ENOTSOCK for a descriptor that is no socket, EAFNOSUPPORT for a socket that is no Unix one, and EPROTOTYPE for one that is no stream; the retained artifact descriptor itself raises.
 * ---@param fd integer the Unix stream descriptor
 * ---@return Socket|nil socket the copy, or nil on failure
 * ---@return string error what went wrong, when socket is nil
 * ---@return integer errno the error number, when socket is nil
 */
COSMIC_SYSCALL(adopt_unix, 1);

/*
 * --- Makes a pair of unix stream sockets connected to each other, each closed on exec and nonblocking, with no socket file: what one end writes the other reads. One end's descriptor passed to another process with `sendfds` connects that process to whoever keeps the other.
 * ---@return {Socket}|nil pair the two ends, or nil on failure
 * ---@return string error what went wrong, when pair is nil
 * ---@return integer errno the error number, when pair is nil
 */
COSMIC_SYSCALL(pair, 0);

/*
 * --- Starts connecting a new stream socket to an address, waiting for nothing: a caller waits until the socket is writable ([`Poll.writable`]) and then asks `connected`. It returns the socket once connected or while a TCP connection is being made. A unix one connects or fails at once: ECONNREFUSED where nothing listens at a socket file, ENOENT where there is no file, and, where its listener's backlog is full, EAGAIN on Linux and ECONNREFUSED on macOS, which cannot tell a busy listener from none; a caller that would wait for room asks again. Any other failure of the connect itself is returned at once, EAGAIN included (Linux's where it has no local port or other resource for the connection). A unix path too long to connect to whole is connected to from its directory, and raises where the process cannot return to its working directory after. A "udp" address makes a datagram socket, connected at once: `send` sends its peer one datagram, and `recv` takes one of its peer's alone, cut to max_bytes.
 * ---@param address Address where to connect
 * ---@return Socket|nil socket the socket, connected or connecting, closed on exec and nonblocking, or nil on failure
 * ---@return string error what went wrong, when socket is nil
 * ---@return integer errno the error number, when socket is nil
 */
COSMIC_SYSCALL(start, 1);

/*
 * --- Whether the connection `start` began on a socket, which has since polled writable, was made: true, or false and what refused it (SO_ERROR), ECONNREFUSED where nothing listens at the port. Asked before the socket is writable, it returns true for a connection still being made.
 * ---@param fd integer the connecting descriptor
 * ---@return boolean ok false once the connection failed
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(connected, 1);

/*
 * --- Sends what of `data` the socket takes now, from byte `from` through byte `to`, so a caller sending the rest after a partial send, or a span of a larger string, copies none of it. Never waits, even on a blocking socket (MSG_DONTWAIT). A peer that has gone fails with EPIPE rather than raising SIGPIPE.
 * ---@param fd integer the connected descriptor
 * ---@param data string the bytes to send
 * ---@param from? integer the first byte to send, from 1 (the default) to one past the last; any other raises
 * ---@param to? integer the last byte to send, from `from` - 1 to the last (the default); any other raises
 * ---@return integer|nil sent how many bytes were sent, from `from`, or nil on failure: EAGAIN when the socket takes none now
 * ---@return string error what went wrong, when sent is nil
 * ---@return integer errno the error number, when sent is nil
 */
COSMIC_SYSCALL(send, 4);

/*
 * --- Takes what has arrived on a connected stream socket, at most max_bytes bytes, without waiting even on a blocking socket (MSG_DONTWAIT): a socket another process handed over, which it may have left blocking, cannot hold this process's thread.
 * ---@param fd integer the connected stream descriptor
 * ---@param max_bytes integer the most bytes to take, from 1 to 65536
 * ---@return string|nil data what arrived, "" once the peer has ended what it sends, or nil on failure: EAGAIN when nothing has arrived
 * ---@return string error what went wrong, when data is nil
 * ---@return integer errno the error number, when data is nil
 */
COSMIC_SYSCALL(recv, 2);

/*
 * --- Checks that a descriptor another process handed over is a Unix stream socket, and on macOS keeps a send to it from raising SIGPIPE (SO_NOSIGPIPE), which a socket made elsewhere need not have set. A non-Unix socket fails EAFNOSUPPORT, another socket kind EPROTOTYPE, and no socket ENOTSOCK.
 * ---@param fd integer the handed-over descriptor
 * ---@return boolean ok false when it is no Unix stream socket or the option cannot be set
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(unix_stream, 1);

/*
 * --- Sends a batch of descriptor copies over a Unix stream socket. The caller retains ownership of its descriptors. The channel carries only batches sent with this call: one NUL marker byte and SCM_RIGHTS ancillary data per batch. A retained artifact descriptor or an alias of it raises. A closed descriptor fails EBADF; a non-Unix channel fails EAFNOSUPPORT, and another socket kind fails EPROTOTYPE. A peer gone fails EPIPE without SIGPIPE. Send a socket with [`internal.cosmic.handoff`], which holds it as this needs. Keep each original open until the receiver has taken its copy: macOS's sweep of descriptors in flight shuts a socket no process holds (its reads end, its waiting bytes are dropped), even one a message still carries.
 * ---@param fd integer the connected Unix stream descriptor
 * ---@param fds {integer} the descriptors to duplicate for the receiver, from 1 to 16
 * ---@return boolean ok false on failure: EAGAIN when the socket takes none now
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(sendfds, 2);

/*
 * --- Receives exactly one descriptor batch from a Unix stream socket. Every received descriptor is closed on exec, with its shared file status flags preserved, and held by a Socket owner even when it is a file rather than a socket. The caller must use only fd/close on such a holder; socket operations still require a socket descriptor. Missing, extra, truncated or malformed ancillary data fails EPROTO and closes every descriptor received. A retained artifact alias raises and is closed too. Nothing received is left open if an allocation fails. The sender retains its originals.
 * ---@param fd integer the connected Unix stream descriptor, reserved for descriptor batches
 * ---@param count integer exactly how many descriptors the batch must hold, from 1 to 16
 * ---@return {Socket}|nil descriptors the owned descriptors, or nil on failure: EAGAIN when nothing is waiting
 * ---@return string error what went wrong, when descriptors is nil
 * ---@return integer errno the error number, when descriptors is nil
 */
COSMIC_SYSCALL(recvfds, 2);

/*
 * --- The address a connected stream socket is connected to: "tcp", with its host and port, or "unix", with the peer's socket file, "" for a peer bound nowhere. It fails ENOTCONN for a socket that is not connected (EINVAL on macOS for one its far side reset), EPROTOTYPE for one that is no stream, EAFNOSUPPORT for one that is neither IPv4, IPv6 nor unix, and ENOTSOCK for what is no socket.
 * ---@param fd integer the connected descriptor
 * ---@return Address|nil address the peer's address, or nil on failure
 * ---@return string error what went wrong, when address is nil
 * ---@return integer errno the error number, when address is nil
 */
COSMIC_SYSCALL(peer, 1);

/*
 * --- The user that owns the far end of a connected stream socket: over a unix socket the peer's credentials (SO_PEERCRED on Linux, getpeereid on macOS); over TCP, the owner of the socket of this host at the far end, found in the kernel's table of connections (/proc/self/net/tcp and tcp6 on Linux, the sysctl net.inet.tcp.pcblist_n on macOS), or, for one not yet accepted, the owner of its listener. It fails ESRCH where no socket of this host is the far end (a peer elsewhere, or one gone: on Linux one its process has closed, unless the table still names a user other than root for it), ENOTCONN for a socket that is not connected, and EAFNOSUPPORT for one that is neither IPv4, IPv6 nor unix.
 * ---@param fd integer the connected descriptor
 * ---@param dialed boolean whether this end made the connection: only then can the far end be one yet to be accepted
 * ---@return integer|nil uid the user id, or nil on failure
 * ---@return string error what went wrong, when uid is nil
 * ---@return integer errno the error number, when uid is nil
 */
COSMIC_SYSCALL(peer_user, 2);

/*
 * --- The process at the far end of a connected unix stream socket, by its id as this process sees it (SO_PEERCRED on Linux, LOCAL_PEERPID on macOS). On Linux it is the process that made the connection. It fails ESRCH for a process that this one's pid namespace does not have and for a socket with no such peer, as one over TCP on Linux.
 * ---@param fd integer the connected descriptor
 * ---@return integer|nil pid the process id, or nil on failure
 * ---@return string error what went wrong, when pid is nil
 * ---@return integer errno the error number, when pid is nil
 */
COSMIC_SYSCALL(peer_process, 1);

/*
 * --- Whether the far end of a connected stream socket has gone: it has ended what it sends (closed, or shut its writing down) or the connection has failed (reset). Bytes it sent before its end, still unread, do not hide the end; bytes with no end after them say it is there. It reads nothing, waits for nothing and sends nothing. A descriptor that is no stream socket, or one the system cannot ask about, is gone: true unless the peer is plainly there.
 * ---@param fd integer the connected descriptor
 * ---@return boolean gone whether the far end has gone
 */
COSMIC_SYSCALL(peer_gone, 1);

/*
 * --- Where a socket is bound: a TCP one's host and port, the port the kernel chose for one listening at port 0, or a unix one's path as it was bound -- its file's own name alone, for a path too long to bind whole -- "" for one bound nowhere.
 * ---@param fd integer the descriptor
 * ---@return Address|nil address its address, or nil on failure
 * ---@return string error what went wrong, when address is nil
 * ---@return integer errno the error number, when address is nil
 */
COSMIC_SYSCALL(bound, 1);

/*
 * --- Makes the close of the connected TCP socket `fd` a reset: SO_LINGER on, with no time to linger, so the close sends RST at once and discards what was not yet sent, and the peer, once it has read what came before, is told ECONNRESET (or EPIPE on a write) rather than reading the end of the stream. A socket of another kind has no reset; what its close does then is the system's.
 * ---@param fd integer the connected descriptor
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(reset_on_close, 1);

/*
 * --- Sets keepalive on the TCP socket `fd`, a listener's passing to each connection it accepts: with `seconds` above 0 the kernel probes a connection quiet that long, then each `seconds` more, and after 9 unanswered fails it ETIMEDOUT (SO_KEEPALIVE, TCP_KEEPIDLE or macOS's TCP_KEEPALIVE, TCP_KEEPINTVL, TCP_KEEPCNT); 0 turns probes off. Every TCP socket this table makes, and every listener it adopts, starts with 60 seconds where the system takes it; one that refuses it is made even so. On macOS `accept` gives each connection its listener's quiet time, which XNU does not copy.
 * ---@param fd integer the TCP descriptor
 * ---@param seconds integer from 0 to 32767
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(keepalive, 2);

/*
 * --- A TCP socket's keepalive, as the system holds it.
 * ---@class KeepaliveSettings
 * ---@field on boolean whether probes are sent (SO_KEEPALIVE)
 * ---@field idle integer seconds a connection is quiet before the first probe
 * ---@field interval integer seconds between probes
 * ---@field probes integer probes unanswered before the connection fails
 */

/*
 * --- Reads back what `keepalive` set (getsockopt of the same options).
 * ---@param fd integer the TCP descriptor
 * ---@return KeepaliveSettings|nil settings the settings, or nil on failure
 * ---@return string error what went wrong, when settings is nil
 * ---@return integer errno the error number, when settings is nil
 */
COSMIC_SYSCALL(keepalive_settings, 1);

/*
 * --- Ends one direction of a connection, or both: after "write" the peer reads the end of what was sent.
 * ---@param fd integer the connected descriptor
 * ---@param how string "read", "write" or "both"
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(shutdown, 2);

/*
 * --- The error numbers a caller acts on from the calls above, and the bound on a socket file's name, from this libc.
 * ---@class Constants
 * ---@field EAGAIN integer nothing to take or send now, or, on Linux, a unix listener's backlog full to `start`: wait, then ask again
 * ---@field EINTR integer a signal was caught while a call waited
 * ---@field ETIMEDOUT integer the far side did not answer in the time a call allows
 * ---@field EADDRINUSE integer an address taken: a socket file or port another has
 * ---@field ECONNREFUSED integer nothing listens at an address
 * ---@field ENOTSOCK integer `listen` with `replace`: the file at a unix path is no socket file
 * ---@field EPROTO integer a descriptor batch was malformed, truncated, or held a different count
 * ---@field EPROTOTYPE integer a descriptor channel was not a stream socket
 * ---@field ENOTCONN integer `peer`: the socket is connected to nothing, as one its far side reset is on Linux (macOS fails with EINVAL for that)
 * ---@field EINVAL integer a "tcp" host is no numeric address
 * ---@field ENAMETOOLONG integer a unix path's file name is past `SOCKET_NAME_MAX`, or its directory past the platform's bound on a path
 * ---@field SOCKET_NAME_MAX integer the most bytes a socket file's own name may take: 107 on Linux, 103 on macOS
 */
COSMIC_CONSTANT(EAGAIN)
COSMIC_CONSTANT(EINTR)
COSMIC_CONSTANT(ETIMEDOUT)
COSMIC_CONSTANT(EADDRINUSE)
COSMIC_CONSTANT(ECONNREFUSED)
COSMIC_CONSTANT(ENOTSOCK)
COSMIC_CONSTANT(EPROTO)
COSMIC_CONSTANT(EPROTOTYPE)
COSMIC_CONSTANT(ENOTCONN)
COSMIC_CONSTANT(EINVAL)
COSMIC_CONSTANT(ENAMETOOLONG)
COSMIC_CONSTANT(SOCKET_NAME_MAX)
