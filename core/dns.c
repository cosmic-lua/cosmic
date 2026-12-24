/* DNS messages (RFC 1035) read into Lua's tables. Every byte is read by
 * core/dns.wuffs, whose compiler proves that it reads inside the message
 * and that each length it answers fits there; this file says what each
 * type of record holds, and makes the tables. */

#include "dns.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "dns_wuffs.h"
#include "lauxlib.h"

enum {
  type_a = 1,
  type_ns = 2,
  type_cname = 5,
  type_soa = 6,
  type_ptr = 12,
  type_mx = 15,
  type_txt = 16,
  type_aaaa = 28,
  type_srv = 33,
  type_svcb = 64,
  type_https = 65,
  type_caa = 257
};

/* The keys of the params of an SVCB record that have a field
 * (RFC 9460). */
enum {
  key_mandatory = 0,
  key_alpn = 1,
  key_no_default_alpn = 2,
  key_port = 3,
  key_ipv4hint = 4,
  key_ech = 5,
  key_ipv6hint = 6
};

/* The text of a name of 255 bytes on the wire: 253 bytes in 4 labels at
 * the least, each byte 4 in the text (`\000`), and the dots. The reader
 * asks for 4 bytes of room ahead of each byte. */
enum { name_room = 1024 };

/* What one call reads: the reader, the message, and the stack index of
 * the table of the names read, each under the place of its first label.
 * A message's pointers lead to a few names many times over, so each is
 * made a string once: the memory of a message stays near its size, not
 * its size times the names a pointer stands for. */
struct message {
  lua_State *L;
  wuffs_dns__reader reader;
  wuffs_base__slice_u8 src;
  int names;
  /* Why the message is refused, NULL until it is. */
  const char *why;
  uint8_t text[name_room];
};

/* Whether `status` is no error. One is kept as why the message is
 * refused: every function here that returns false leaves that there, and
 * what it had pushed to the end of the call. */
static bool went_on (struct message *m, wuffs_base__status status) {
  if (wuffs_base__status__is_ok(&status)) return true;
  /* The parser's words begin with its package's name, "dns: ". */
  const char *why = wuffs_base__status__message(&status);
  const char *said = strchr(why, ' ');
  m->why = said != NULL ? said + 1 : why;
  return false;
}

static bool refused (struct message *m, const char *why) {
  m->why = why;
  return false;
}

/* Pushes the bytes the reader found last. */
static void push_found (struct message *m) {
  size_t length = (size_t)wuffs_dns__reader__length(&m->reader);
  const uint8_t *end = m->src.ptr + (size_t)wuffs_dns__reader__end(&m->reader);
  lua_pushlstring(m->L, (const char *)(end - length), length);
}

static bool push_bytes (struct message *m, size_t length) {
  if (!went_on(m, wuffs_dns__reader__bytes(&m->reader, m->src, length))) return false;
  push_found(m);
  return true;
}

static bool push_name (struct message *m) {
  lua_State *L = m->L;
  wuffs_base__slice_u8 text = wuffs_base__make_slice_u8(m->text, sizeof m->text);
  if (!went_on(m, wuffs_dns__reader__name(&m->reader, text, m->src))) return false;
  lua_Integer first = (lua_Integer)wuffs_dns__reader__first(&m->reader);
  if (lua_rawgeti(L, m->names, first) != LUA_TNIL) return true;
  lua_pop(L, 1);
  size_t size = (size_t)wuffs_dns__reader__text(&m->reader);
  if (size == 0) {
    lua_pushliteral(L, ".");
  } else {
    lua_pushlstring(L, (const char *)m->text, size);
  }
  lua_pushvalue(L, -1);
  lua_rawseti(L, m->names, first);
  return true;
}

/* The table on top has the field `key` set by each of these. */

static bool set_name (struct message *m, const char *key) {
  if (!push_name(m)) return false;
  lua_setfield(m->L, -2, key);
  return true;
}

static void set_value (struct message *m, const char *key) {
  lua_pushinteger(m->L, wuffs_dns__reader__value(&m->reader));
  lua_setfield(m->L, -2, key);
}

static bool set_short (struct message *m, const char *key) {
  if (!went_on(m, wuffs_dns__reader__short(&m->reader, m->src))) return false;
  set_value(m, key);
  return true;
}

static bool set_long (struct message *m, const char *key) {
  if (!went_on(m, wuffs_dns__reader__long(&m->reader, m->src))) return false;
  set_value(m, key);
  return true;
}

static void set_bool (lua_State *L, const char *key, bool value) {
  lua_pushboolean(L, value);
  lua_setfield(L, -2, key);
}

/* Pushes the 4 bytes at `at` as an IPv4 address after `before`. */
static void push_ipv4 (lua_State *L, const char *before, const uint8_t *at) {
  char text[32];
  int size = snprintf(text, sizeof text, "%s%d.%d.%d.%d", before, at[0], at[1], at[2], at[3]);
  lua_pushlstring(L, text, (size_t)size);
}

/* Pushes the 16 bytes at `at` in the text of RFC 5952: lower-case
 * hexadecimal, no zero before a group, and `::` for the longest run of
 * two or more zero groups, the first of them where two are as long. An
 * IPv4-mapped address ends in the IPv4 address. The system's inet_ntop
 * differs by system. */
static void push_ipv6 (lua_State *L, const uint8_t *at) {
  unsigned groups[8];
  int run_at = 8, run_length = 1, zeros = 0;
  for (int i = 0; i < 8; i++) {
    groups[i] = (unsigned)at[2 * i] << 8 | at[2 * i + 1];
    zeros = groups[i] == 0 ? zeros + 1 : 0;
    if (zeros > run_length) {
      run_length = zeros;
      run_at = i - zeros + 1;
    }
  }
  if (run_at == 0 && run_length == 5 && groups[5] == 0xffff) {
    push_ipv4(L, "::ffff:", at + 12);
    return;
  }
  char text[48];
  int size = 0;
  for (int i = 0; i < 8; i++) {
    if (i == run_at) {
      text[size++] = ':';
      if (i + run_length == 8) text[size++] = ':';
      i += run_length - 1;
      continue;
    }
    if (i > 0) text[size++] = ':';
    size += snprintf(text + size, sizeof text - (size_t)size, "%x", groups[i]);
  }
  lua_pushlstring(L, text, (size_t)size);
}

/* Pushes the next bytes of the open piece as an address of `size` of
 * them, 4 or 16. */
static bool push_address (struct message *m, size_t size) {
  if (!went_on(m, wuffs_dns__reader__bytes(&m->reader, m->src, size))) return false;
  const uint8_t *end = m->src.ptr + (size_t)wuffs_dns__reader__end(&m->reader);
  size_t found = (size_t)wuffs_dns__reader__length(&m->reader);
  if (found != size) return refused(m, "an address is cut short");
  if (size == 4) {
    push_ipv4(m->L, "", end - found);
  } else {
    push_ipv6(m->L, end - found);
  }
  return true;
}

/* Pushes the strings to the end of the open piece, each after its length,
 * as a list. An empty one is refused where `named`. */
static bool push_strings (struct message *m, bool named) {
  lua_State *L = m->L;
  lua_newtable(L);
  for (lua_Integer count = 1; wuffs_dns__reader__left(&m->reader) > 0; count++) {
    if (!went_on(m, wuffs_dns__reader__string(&m->reader, m->src))) return false;
    if (named && wuffs_dns__reader__length(&m->reader) == 0) return refused(m, "a protocol of an SVCB or HTTPS record is empty");
    push_found(m);
    lua_rawseti(L, -2, count);
  }
  return true;
}

/* Sets the field of the param of `key` of the table on top, or puts its
 * value in the table `others`, which is made where it is nil. */
static bool read_param (struct message *m, uint32_t key, int others) {
  lua_State *L = m->L;
  size_t left = (size_t)wuffs_dns__reader__left(&m->reader);
  if (left == 0 && key <= key_ipv6hint && key != key_no_default_alpn) {
    return refused(m, "a param of an SVCB or HTTPS record is empty");
  }
  switch (key) {
    case key_mandatory: {
      lua_newtable(L);
      uint32_t last = key_mandatory;
      for (lua_Integer count = 1; wuffs_dns__reader__left(&m->reader) > 0; count++) {
        if (!went_on(m, wuffs_dns__reader__short(&m->reader, m->src))) return false;
        uint32_t named = wuffs_dns__reader__value(&m->reader);
        if (named <= last) return refused(m, "the mandatory params of an SVCB or HTTPS record are not in order");
        last = named;
        lua_pushinteger(L, named);
        lua_rawseti(L, -2, count);
      }
      lua_setfield(L, -2, "mandatory");
      return true;
    }
    case key_alpn:
    if (!push_strings(m, true)) return false;
    lua_setfield(L, -2, "alpn");
    return true;
    case key_no_default_alpn:
    set_bool(L, "no_default_alpn", true);
    return true;
    case key_port:
    return set_short(m, "port");
    case key_ipv4hint:
    case key_ipv6hint:
    lua_newtable(L);
    for (lua_Integer count = 1; wuffs_dns__reader__left(&m->reader) > 0; count++) {
      if (!push_address(m, key == key_ipv4hint ? 4 : 16)) return false;
      lua_rawseti(L, -2, count);
    }
    lua_setfield(L, -2, key == key_ipv4hint ? "ipv4hint" : "ipv6hint");
    return true;
    case key_ech:
    if (!push_bytes(m, left)) return false;
    lua_setfield(L, -2, "ech");
    return true;
    default:
    if (lua_isnil(L, others)) {
      lua_newtable(L);
      lua_replace(L, others);
    }
    if (!push_bytes(m, left)) return false;
    lua_rawseti(L, others, (lua_Integer)key);
    return true;
  }
}

/* Pushes the data of an SVCB or HTTPS record. */
static bool push_svcb (struct message *m) {
  lua_State *L = m->L;
  lua_pushnil(L);
  int others = lua_gettop(L);
  lua_newtable(L);
  set_bool(L, "no_default_alpn", false);
  if (!set_short(m, "priority") || !set_name(m, "target")) return false;
  while (wuffs_dns__reader__left(&m->reader) > 0) {
    if (!went_on(m, wuffs_dns__reader__param(&m->reader, m->src))) return false;
    if (!read_param(m, wuffs_dns__reader__value(&m->reader), others)) return false;
    if (!went_on(m, wuffs_dns__reader__close_param(&m->reader))) return false;
  }
  lua_insert(L, others);
  lua_setfield(L, others, "others");
  return true;
}

/* Sets the field of the record on top that its type has, from its data,
 * which is open; a type with no field has its data left. */
static bool read_data (struct message *m) {
  lua_State *L = m->L;
  switch (wuffs_dns__reader__type(&m->reader)) {
    case type_a:
    if (!push_address(m, 4)) return false;
    lua_setfield(L, -2, "address");
    return true;
    case type_aaaa:
    if (!push_address(m, 16)) return false;
    lua_setfield(L, -2, "address");
    return true;
    case type_ns:
    case type_cname:
    case type_ptr:
    return set_name(m, "target");
    case type_mx:
    lua_createtable(L, 0, 2);
    if (!set_short(m, "preference") || !set_name(m, "exchange")) return false;
    lua_setfield(L, -2, "mx");
    return true;
    case type_txt:
    if (!push_strings(m, false)) return false;
    if (lua_rawlen(L, -1) == 0) {
      lua_pushliteral(L, "");
      lua_rawseti(L, -2, 1);
    }
    lua_setfield(L, -2, "txt");
    return true;
    case type_srv:
    lua_createtable(L, 0, 4);
    if (!set_short(m, "priority") || !set_short(m, "weight") || !set_short(m, "port") || !set_name(m, "target")) return false;
    lua_setfield(L, -2, "srv");
    return true;
    case type_soa:
    lua_createtable(L, 0, 7);
    if (!set_name(m, "mname") || !set_name(m, "rname") || !set_long(m, "serial") || !set_long(m, "refresh") ||
        !set_long(m, "retry") || !set_long(m, "expire") || !set_long(m, "minimum")) return false;
    lua_setfield(L, -2, "soa");
    return true;
    case type_caa:
    lua_createtable(L, 0, 3);
    if (!went_on(m, wuffs_dns__reader__byte(&m->reader, m->src))) return false;
    set_value(m, "flags");
    if (!went_on(m, wuffs_dns__reader__string(&m->reader, m->src))) return false;
    if (wuffs_dns__reader__length(&m->reader) == 0) return refused(m, "the tag of a CAA record is empty");
    push_found(m);
    lua_setfield(L, -2, "tag");
    if (!push_bytes(m, (size_t)wuffs_dns__reader__left(&m->reader))) return false;
    lua_setfield(L, -2, "value");
    lua_setfield(L, -2, "caa");
    return true;
    case type_svcb:
    case type_https:
    if (!push_svcb(m)) return false;
    lua_setfield(L, -2, "svcb");
    return true;
    default:
    wuffs_dns__reader__skip(&m->reader);
    return true;
  }
}

/* The class of the internet, and the top bit of a class, which is no part
 * of it. */
enum { class_internet = 1, class_top = 0x8000 };

/* Sets the class and the type of the question or record on top. */
static void set_kind (struct message *m, const char *top) {
  lua_State *L = m->L;
  uint32_t class = wuffs_dns__reader__class(&m->reader);
  lua_pushinteger(L, wuffs_dns__reader__type(&m->reader));
  lua_setfield(L, -2, "type");
  lua_pushinteger(L, class & ~(uint32_t)class_top);
  lua_setfield(L, -2, "class");
  set_bool(L, top, (class & class_top) != 0);
}

/* Pushes a question. */
static bool push_question (struct message *m) {
  lua_createtable(m->L, 0, 4);
  if (!set_name(m, "name")) return false;
  if (!went_on(m, wuffs_dns__reader__question(&m->reader, m->src))) return false;
  set_kind(m, "unicast_response");
  return true;
}

/* Pushes a record. */
static bool push_record (struct message *m) {
  lua_State *L = m->L;
  lua_createtable(L, 0, 7);
  if (!set_name(m, "name")) return false;
  if (!went_on(m, wuffs_dns__reader__record(&m->reader, m->src))) return false;
  set_kind(m, "cache_flush");
  lua_pushinteger(L, wuffs_dns__reader__ttl(&m->reader));
  lua_setfield(L, -2, "ttl_seconds");
  push_found(m);
  lua_setfield(L, -2, "rdata");
  if ((wuffs_dns__reader__class(&m->reader) & ~(uint32_t)class_top) == class_internet) {
    if (!read_data(m)) return false;
  } else {
    wuffs_dns__reader__skip(&m->reader);
  }
  return went_on(m, wuffs_dns__reader__close_record(&m->reader, m->src));
}

/* Pushes a message's table. */
static bool push_message (struct message *m) {
  lua_State *L = m->L;
  if (!went_on(m, wuffs_dns__reader__header(&m->reader, m->src))) return false;
  uint32_t flags = wuffs_dns__reader__flags(&m->reader);
  lua_createtable(L, 0, 14);
  lua_pushinteger(L, wuffs_dns__reader__id(&m->reader));
  lua_setfield(L, -2, "id");
  lua_pushinteger(L, flags >> 11 & 0xf);
  lua_setfield(L, -2, "opcode");
  lua_pushinteger(L, flags & 0xf);
  lua_setfield(L, -2, "rcode");
  set_bool(L, "response", (flags & 0x8000) != 0);
  set_bool(L, "authoritative", (flags & 0x0400) != 0);
  set_bool(L, "truncated", (flags & 0x0200) != 0);
  set_bool(L, "recursion_desired", (flags & 0x0100) != 0);
  set_bool(L, "recursion_available", (flags & 0x0080) != 0);
  set_bool(L, "authentic_data", (flags & 0x0020) != 0);
  set_bool(L, "checking_disabled", (flags & 0x0010) != 0);
  static const char *const sections[] = { "questions", "answers", "authorities", "additionals" };
  for (uint32_t section = 0; section < 4; section++) {
    /* The header's count is held to what the bytes could be. */
    uint32_t count = wuffs_dns__reader__count(&m->reader, section);
    lua_createtable(L, (int)count, 0);
    for (uint32_t i = 1; i <= count; i++) {
      if (!(section == 0 ? push_question(m) : push_record(m))) return false;
      lua_rawseti(L, -2, (lua_Integer)i);
    }
    lua_setfield(L, -2, sections[section]);
  }
  if (wuffs_dns__reader__left(&m->reader) > 0) return refused(m, "bytes follow the last record");
  return true;
}

/* `decode(data)`: the message in the bytes `data`, or nil and why. */
static int dns_decode (lua_State *L) {
  size_t size;
  const char *data = luaL_checklstring(L, 1, &size);
  lua_settop(L, 1);
  struct message m;
  m.L = L;
  m.why = NULL;
  wuffs_base__status status = wuffs_dns__reader__initialize(&m.reader, sizeof m.reader, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) return luaL_error(L, "%s", wuffs_base__status__message(&status));
  /* Nothing writes through this: Wuffs has one slice type in C for both. */
  m.src = wuffs_base__make_slice_u8((uint8_t *)data, size);
  lua_newtable(L);
  m.names = lua_gettop(L);
  if (push_message(&m)) return 1;
  lua_pushnil(L);
  lua_pushstring(L, m.why);
  return 2;
}

static const luaL_Reg module[] = {
  {"decode", dns_decode},
  {NULL, NULL}
};

int cosmic_open_dns (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
