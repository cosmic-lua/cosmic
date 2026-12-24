/*
 * What core/address.h declares.
 */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#define _GNU_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <string.h>

#include "address.h"
#include "check.h"
#include "fail.h"
#include "lauxlib.h"
#include "syscalls.h"

/* libc's numeric parsers differ on leading zeroes and scoped IPv6.
 * Require four decimal octets without leading zeroes, including the IPv4
 * tail of a mapped IPv6 address; IPv6 otherwise uses only hex and colons. */
static bool plain_numeric (const char *host, size_t size) {
  bool ipv6 = false;
  const char *v4 = host;
  const char *end = host + size;
  for (const char *at = host; at < end; at++) {
    char c = *at;
    if (c == ':') {
      ipv6 = true;
      v4 = at + 1;
    } else if (c != '.' && !(c >= '0' && c <= '9') &&
               !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F')) {
      return false;
    }
  }
  if (ipv6 && memchr(v4, '.', (size_t)(end - v4)) == NULL) {
    return memchr(host, '.', size) == NULL;
  }
  unsigned octets = 0;
  const char *at = v4;
  while (at < end) {
    const char *start = at;
    unsigned value = 0;
    while (at < end && *at >= '0' && *at <= '9') {
      if (at - start >= 3) return false;
      value = value * 10 + (unsigned)(*at++ - '0');
    }
    if (at == start || value > 255 || (at - start > 1 && *start == '0')) return false;
    octets++;
    if (at == end) return octets == 4;
    if (*at++ != '.' || at == end) return false;
  }
  return false;
}

bool cosmic_address_numeric (const char *name, size_t size, int *family, unsigned char *out) {
  if (!plain_numeric(name, size)) return false;
  if (strchr(name, ':') == NULL && inet_pton(AF_INET, name, out) == 1) {
    *family = AF_INET;
    return true;
  }
  if (inet_pton(AF_INET6, name, out) == 1) {
    *family = AF_INET6;
    return true;
  }
  return false;
}

/* The "tcp" address of the table at `index` in `*out`: 0, or EINVAL for
 * a host that is no numeric IPv4 or IPv6 address -- a name, a NUL in
 * it, an IPv6 scope -- which a caller may meet at runtime. A host that
 * is no string, or a port that is no integer from 0 to 65535, raises. */
static int tcp_address_of (lua_State *L, int index, struct cosmic_address *out) {
  lua_getfield(L, index, "port");
  lua_Integer port = lua_isinteger(L, -1) ? lua_tointeger(L, -1) : -1;
  if (port < 0 || port > 65535) {
    return luaL_argerror(L, index, "port must be a whole number from 0 to 65535");
  }
  lua_pop(L, 1);
  lua_getfield(L, index, "host");
  if (lua_type(L, -1) != LUA_TSTRING) return luaL_argerror(L, index, "host must be a string");
  size_t size = 0;
  const char *host = lua_tolstring(L, -1, &size);
  int family = 0;
  unsigned char raw[sizeof (struct in6_addr)];
  int failure = 0;
  if (!cosmic_address_numeric(host, size, &family, raw)) {
    failure = EINVAL;
  } else if (family == AF_INET) {
    struct sockaddr_in *v4 = (struct sockaddr_in *)&out->address;
    v4->sin_family = AF_INET;
    memcpy(&v4->sin_addr, raw, sizeof v4->sin_addr);
    v4->sin_port = htons((uint16_t)port);
    out->length = (socklen_t)sizeof *v4;
  } else {
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&out->address;
    v6->sin6_family = AF_INET6;
    memcpy(&v6->sin6_addr, raw, sizeof v6->sin6_addr);
    v6->sin6_port = htons((uint16_t)port);
    out->length = (socklen_t)sizeof *v6;
  }
  lua_pop(L, 1);
  return failure;
}

int cosmic_address_of (lua_State *L, int index, struct cosmic_address *out) {
  /* The argument errors here, and in tcp_address_of, are the raw binding's
   * last line of defence: cosmic.net checks an address first and raises
   * "net: address must be ...", so only a caller of the binding itself
   * meets them, in luaL_argerror's own form. That is decided, not a gap. */
  memset(&out->address, 0, sizeof out->address);
  out->length = 0;
  out->directory[0] = '\0';
  luaL_checktype(L, index, LUA_TTABLE);
  lua_getfield(L, index, "kind");
  const char *kind = lua_tostring(L, -1);
  bool tcp = kind != NULL && strcmp(kind, "tcp") == 0;
  if (!tcp && (kind == NULL || strcmp(kind, "unix") != 0)) {
    return luaL_argerror(L, index, "kind must be \"unix\" or \"tcp\"");
  }
  lua_pop(L, 1);
  if (tcp) return tcp_address_of(L, index, out);
  lua_getfield(L, index, "path");
  if (lua_type(L, -1) != LUA_TSTRING) return luaL_argerror(L, index, "path must be a string");
  const char *path = cosmic_path(L, lua_gettop(L));
  size_t size = lua_rawlen(L, -1);
  if (size == 0) return luaL_argerror(L, index, "path is empty");
  struct sockaddr_un *unix_address = (struct sockaddr_un *)&out->address;
  const char *name = path;
  size_t name_size = size;
  int failure = 0;
  if (path == NULL) {
    failure = EINVAL;
  } else if (size > (size_t)SOCKET_NAME_MAX) {
    /* The kernel would take a path that fills sun_path with no NUL after
     * it, which no other program could name back; one past it is
     * reached from its directory instead. */
    size_t slash = size;
    while (slash > 0 && path[slash - 1] != '/') slash--;
    name = path + slash;
    name_size = size - slash;
    size_t directory_size = slash > 1 ? slash - 1 : slash;
    if (slash == 0 || name_size > (size_t)SOCKET_NAME_MAX ||
        directory_size >= sizeof out->directory) {
      failure = ENAMETOOLONG;
    } else if (name_size == 0) {
      failure = EISDIR;
    } else {
      memcpy(out->directory, path, directory_size);
      out->directory[directory_size] = '\0';
    }
  }
  if (failure == 0) {
    unix_address->sun_family = AF_UNIX;
    memcpy(unix_address->sun_path, name, name_size);
    out->length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + name_size + 1);
  }
  lua_pop(L, 1);
  return failure;
}

int cosmic_address_of_datagram (lua_State *L, int index, struct cosmic_address *out) {
  memset(out, 0, sizeof *out);
  luaL_checktype(L, index, LUA_TTABLE);
  lua_getfield(L, index, "kind");
  size_t size = 0;
  const char *kind = lua_tolstring(L, -1, &size);
  luaL_argcheck(L, kind != NULL && size == 3 && memcmp(kind, "udp", 3) == 0,
    index, "kind must be \"udp\"");
  lua_pop(L, 1);
  return tcp_address_of(L, index, out);
}

int cosmic_address_named (const struct sockaddr_storage *address,
                          char host[INET6_ADDRSTRLEN], int *port) {
  const char *named = NULL;
  if (address->ss_family == AF_INET) {
    const struct sockaddr_in *v4 = (const struct sockaddr_in *)address;
    named = inet_ntop(AF_INET, &v4->sin_addr, host, INET6_ADDRSTRLEN);
    *port = ntohs(v4->sin_port);
  } else if (address->ss_family == AF_INET6) {
    const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)address;
    named = inet_ntop(AF_INET6, &v6->sin6_addr, host, INET6_ADDRSTRLEN);
    *port = ntohs(v6->sin6_port);
  } else {
    return EAFNOSUPPORT;
  }
  return named == NULL ? errno : 0;
}

int cosmic_address_push_inet (lua_State *L, const struct sockaddr_storage *address,
                              const char *kind) {
  char host[INET6_ADDRSTRLEN];
  int port = 0;
  int failure = cosmic_address_named(address, host, &port);
  if (failure != 0) return cosmic_fail(L, failure);
  lua_createtable(L, 0, 3);
  lua_pushstring(L, kind);
  lua_setfield(L, -2, "kind");
  lua_pushstring(L, host);
  lua_setfield(L, -2, "host");
  lua_pushinteger(L, port);
  lua_setfield(L, -2, "port");
  return 1;
}

int cosmic_address_push (lua_State *L, const struct sockaddr_storage *address,
                         socklen_t length) {
  if (address->ss_family == AF_INET || address->ss_family == AF_INET6) {
    return cosmic_address_push_inet(L, address, "tcp");
  }
  const struct sockaddr_un *unix_address = (const struct sockaddr_un *)address;
  size_t offset = offsetof(struct sockaddr_un, sun_path);
  if (address->ss_family != AF_UNIX && !(address->ss_family == 0 && length <= offset)) {
    return cosmic_fail(L, EAFNOSUPPORT);
  }
  size_t size = 0;
  if (length > offset) {
    size_t most = (size_t)length - offset;
    if (most > sizeof unix_address->sun_path) most = sizeof unix_address->sun_path;
    size = strnlen(unix_address->sun_path, most);
  }
  lua_createtable(L, 0, 2);
  lua_pushliteral(L, "unix");
  lua_setfield(L, -2, "kind");
  lua_pushlstring(L, unix_address->sun_path, size);
  lua_setfield(L, -2, "path");
  return 1;
}

void cosmic_address_bytes (const struct sockaddr_storage *address, unsigned char out[16]) {
  memset(out, 0, 16);
  if (address->ss_family == AF_INET) {
    const struct sockaddr_in *in = (const struct sockaddr_in *)address;
    out[10] = 0xff;
    out[11] = 0xff;
    memcpy(out + 12, &in->sin_addr, 4);
  } else {
    memcpy(out, &((const struct sockaddr_in6 *)address)->sin6_addr, 16);
  }
}

uint16_t cosmic_address_port (const struct sockaddr_storage *address) {
  if (address->ss_family == AF_INET) return ((const struct sockaddr_in *)address)->sin_port;
  return ((const struct sockaddr_in6 *)address)->sin6_port;
}
