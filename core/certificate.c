/* What an X.509 certificate says of itself, as words and as Lua values.
 * It reads a certificate the caller parsed, and asks nothing of a
 * connection, a trust store or the system: core/tls.c and core/trust.c do. */

#include "certificate.h"

#include <arpa/inet.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

#include <openssl/asn1.h>
#include <openssl/mem.h>
#include <openssl/obj.h>

#include "lauxlib.h"

/* Pushes the Subject Alternative Names of `sans` whose type is `type`,
 * as a list: each as the certificate holds it, an IP address in its
 * text form. */
static void push_sans (lua_State *L, const GENERAL_NAMES *sans, int type) {
  lua_newtable(L);
  int count = 0;
  for (size_t i = 0; i < sk_GENERAL_NAME_num(sans); i++) {
    const GENERAL_NAME *san = sk_GENERAL_NAME_value(sans, i);
    if (san->type != type) continue;
    const ASN1_STRING *value = san->d.ia5;
    if (type == GEN_IPADD) {
      value = san->d.iPAddress;
      int length = ASN1_STRING_length(value);
      char text[64];
      if ((length != 4 && length != 16) ||
          inet_ntop(length == 4 ? AF_INET : AF_INET6,
                    ASN1_STRING_get0_data(value), text, sizeof text) == NULL) {
        continue;
      }
      lua_pushstring(L, text);
    } else {
      lua_pushlstring(L, (const char *)ASN1_STRING_get0_data(value),
                      (size_t)ASN1_STRING_length(value));
    }
    lua_rawseti(L, -2, ++count);
  }
}

/* Appends `text` of `size` bytes to `out` at `*at`, of `room` bytes,
 * '?' for each byte that is no printable ASCII, and keeps it ended. */
static void dn_add (char *out, size_t room, size_t *at, const char *text,
                    size_t size) {
  for (size_t i = 0; i < size && *at + 1 < room; i++) {
    unsigned char c = (unsigned char)text[i];
    out[(*at)++] = c >= 0x20 && c < 0x7f ? (char)c : '?';
  }
  out[*at] = '\0';
}

void cosmic_certificate_name_words (const X509_NAME *dn, char *out, size_t room) {
  size_t at = 0;
  out[0] = '\0';
  int set = -1;
  for (int i = 0; i < X509_NAME_entry_count(dn); i++) {
    const X509_NAME_ENTRY *entry = X509_NAME_get_entry(dn, i);
    int entry_set = X509_NAME_ENTRY_set(entry);
    if (i > 0) {
      const char *joint = entry_set == set ? " + " : ", ";
      dn_add(out, room, &at, joint, strlen(joint));
    }
    set = entry_set;
    const ASN1_OBJECT *object = X509_NAME_ENTRY_get_object(entry);
    int nid = OBJ_obj2nid(object);
    const char *short_name = nid != NID_undef ? OBJ_nid2sn(nid) : NULL;
    char oid[80];
    if (short_name == NULL) {
      if (OBJ_obj2txt(oid, sizeof oid, object, 1) <= 0) oid[0] = '\0';
      short_name = oid;
    }
    dn_add(out, room, &at, short_name, strlen(short_name));
    dn_add(out, room, &at, "=", 1);
    unsigned char *utf8 = NULL;
    int length = ASN1_STRING_to_UTF8(&utf8, X509_NAME_ENTRY_get_data(entry));
    if (length >= 0) dn_add(out, room, &at, (const char *)utf8, (size_t)length);
    OPENSSL_free(utf8);
  }
}

/* Writes the serial number of `crt` into `out`, of `room` bytes, as
 * colon-separated hex pairs of its DER content ("01:AB"): a positive
 * serial whose first byte has its high bit set is "00:" first. */
static void serial_words (const X509 *crt, char *out, size_t room) {
  const ASN1_INTEGER *serial = X509_get0_serialNumber(crt);
  const unsigned char *bytes = ASN1_STRING_get0_data(serial);
  int length = ASN1_STRING_length(serial);
  size_t at = 0;
  out[0] = '\0';
  if (length > 0 && (bytes[0] & 0x80) != 0 &&
      ASN1_STRING_type(serial) == V_ASN1_INTEGER && room >= 3) {
    at += (size_t)snprintf(out, room, "00");
  }
  for (int i = 0; i < length && at + 4 <= room; i++) {
    at += (size_t)snprintf(out + at, room - at, at == 0 ? "%02X" : ":%02X",
                           bytes[i]);
  }
}

/* Pushes the DER `i2d` makes of `object`: true; or "" and false where
 * it cannot. */
static bool push_der (lua_State *L, int (*i2d) (void *, uint8_t **),
                      void *object) {
  int size = i2d(object, NULL);
  if (size <= 0) {
    lua_pushliteral(L, "");
    return false;
  }
  luaL_Buffer b;
  uint8_t *at = (uint8_t *)luaL_buffinitsize(L, &b, (size_t)size);
  uint8_t *end = at;
  if (i2d(object, &end) != size) {
    luaL_pushresultsize(&b, 0);
    return false;
  }
  luaL_pushresultsize(&b, (size_t)size);
  return true;
}

static int x509_der (void *object, uint8_t **out) {
  return i2d_X509(object, out);
}

static int public_key_der (void *object, uint8_t **out) {
  return i2d_X509_PUBKEY(object, out);
}

bool cosmic_certificate_push_der (lua_State *L, X509 *crt) {
  return push_der(L, x509_der, crt);
}

bool cosmic_certificate_push_key (lua_State *L, X509_PUBKEY *key) {
  return push_der(L, public_key_der, key);
}

lua_Integer cosmic_certificate_seconds (const ASN1_TIME *t) {
  int64_t seconds = 0;
  if (t == NULL || ASN1_TIME_to_posix(t, &seconds) != 1) return 0;
  return (lua_Integer)seconds;
}

void cosmic_certificate_push (lua_State *L, X509 *crt, const GENERAL_NAMES *sans) {
  lua_createtable(L, 0, 12);
  (void)cosmic_certificate_push_der(L, crt);
  lua_setfield(L, -2, "der");
  (void)cosmic_certificate_push_key(L, X509_get_X509_PUBKEY(crt));
  lua_setfield(L, -2, "public_key");
  char words[1024];
  cosmic_certificate_name_words(X509_get_subject_name(crt), words, sizeof words);
  lua_pushstring(L, words);
  lua_setfield(L, -2, "subject");
  cosmic_certificate_name_words(X509_get_issuer_name(crt), words, sizeof words);
  lua_pushstring(L, words);
  lua_setfield(L, -2, "issuer");
  char serial[128];
  serial_words(crt, serial, sizeof serial);
  lua_pushstring(L, serial);
  lua_setfield(L, -2, "serial");
  push_sans(L, sans, GEN_DNS);
  lua_setfield(L, -2, "names");
  push_sans(L, sans, GEN_IPADD);
  lua_setfield(L, -2, "addresses");
  push_sans(L, sans, GEN_URI);
  lua_setfield(L, -2, "uris");
  push_sans(L, sans, GEN_EMAIL);
  lua_setfield(L, -2, "emails");
  lua_pushinteger(L, cosmic_certificate_seconds(X509_get0_notBefore(crt)));
  lua_setfield(L, -2, "not_before");
  lua_pushinteger(L, cosmic_certificate_seconds(X509_get0_notAfter(crt)));
  lua_setfield(L, -2, "not_after");
}
