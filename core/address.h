/* An address of a socket, as the table internal/cosmic/socket.d.tl calls
 * an Address, and as the system's sockaddr: core/address.c reads one
 * into the other. It asks nothing of the system, and holds no socket;
 * core/socket.c does. */

#ifndef COSMIC_ADDRESS_H
#define COSMIC_ADDRESS_H

#include <limits.h>
#include <netinet/in.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>
#include <sys/un.h>

#include "lua.h"

/* The longest name a socket file's own name (past its path's last "/")
 * may be: sun_path's size, less the NUL the kernel is handed after it. */
#define SOCKET_NAME_MAX ((lua_Integer)(sizeof ((struct sockaddr_un *)0)->sun_path - 1))

/* Where a socket is. A unix path too long for sun_path is reached from
 * its directory: `directory` names it, and `address` holds the file's
 * own name; `directory` is "" where `address` holds the path whole. */
struct cosmic_address {
  struct sockaddr_storage address;
  socklen_t length;
  char directory[PATH_MAX];
};

/* Where the "unix" or "tcp" table at `index` says a socket is, in
 * `*out`: 0, or the errno a caller meets at runtime (a path holding a
 * NUL, a directory past PATH_MAX, a file's own name past
 * SOCKET_NAME_MAX, a host that is no numeric address). An address no
 * correct program passes -- a kind the table does not read, a path that
 * is no string or is empty, a port out of range -- raises. Nothing is
 * left on the stack, and nothing of it is kept but the copies in
 * `*out`. */
int cosmic_address_of (lua_State *L, int index, struct cosmic_address *out);

/* The same of a "udp" table, and of no other kind. */
int cosmic_address_of_datagram (lua_State *L, int index, struct cosmic_address *out);

/* Whether `name`, `size` bytes with a NUL after them, is a numeric
 * address as a "tcp" address's host is, written to `out`, of 16 bytes,
 * as the raw bytes of the `*family` it names, AF_INET or AF_INET6. */
bool cosmic_address_numeric (const char *name, size_t size, int *family, unsigned char *out);

/* Writes the numeric host of `address`, an IPv4 or IPv6 one, to `host`
 * and its port to `*port`: 0, or EAFNOSUPPORT for another family, or
 * inet_ntop's errno. */
int cosmic_address_named (const struct sockaddr_storage *address,
                          char host[INET6_ADDRSTRLEN], int *port);

/* Pushes the IPv4 or IPv6 address `address` holds as a table of `kind`,
 * "tcp" or "udp": 1, or what `cosmic_fail` pushes for one of another
 * family, EAFNOSUPPORT. */
int cosmic_address_push_inet (lua_State *L, const struct sockaddr_storage *address,
                              const char *kind);

/* Pushes the address `length` bytes of `address` hold, as getsockname
 * or getpeername returned them: 1, or 3 for a family that is neither
 * TCP nor unix. A unix one bound nowhere may have no path, and no
 * family either, and a path's length may count its NUL. */
int cosmic_address_push (lua_State *L, const struct sockaddr_storage *address,
                         socklen_t length);

/* An IPv4 or IPv6 address as 16 bytes, an IPv4 one mapped into IPv6, so
 * the two families compare as one. */
void cosmic_address_bytes (const struct sockaddr_storage *address, unsigned char out[16]);

/* The port of an IPv4 or IPv6 address, in network order. */
uint16_t cosmic_address_port (const struct sockaddr_storage *address);

#endif
