/* What a program of the native host may do, with all that it starts: the
 * JSON that [`cosmic.sandbox`] makes for a page's host, read and asked as
 * `Policy` of core/wasm/host.mjs does. host_check.tl holds both to the same
 * cases. */

#include "inside.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The JSON that is left to read. */
struct reader {
  const char *at, *end;
};

static bool takes (struct reader *r, char c) {
  while (r->at < r->end && strchr(" \t\r\n", *r->at) != NULL) r->at++;
  if (r->at == r->end || *r->at != c) return false;
  r->at++;
  return true;
}

static bool hex4 (struct reader *r, unsigned *out) {
  *out = 0;
  if (r->end - r->at < 4) return false;
  for (int i = 0; i < 4; i++) {
    char c = *r->at++;
    if (!isxdigit((unsigned char)c)) return false;
    *out = *out * 16 + (unsigned)(c <= '9' ? c - '0' : (c | 32) - 'a' + 10);
  }
  return true;
}

static char *put_character (char *to, unsigned c) {
  if (c < 0x80) *to++ = (char)c;
  else {
    int more = c < 0x800 ? 1 : c < 0x10000 ? 2 : 3;
    *to++ = (char)((more == 1 ? 0xc0 : more == 2 ? 0xe0 : 0xf0) | c >> 6 * more);
    while (more-- > 0) *to++ = (char)(0x80 | (c >> 6 * more & 63));
  }
  return to;
}

/* Reads a string, which the caller frees. Returns NULL if none is there, or if
 * it holds a NUL, which no path or host does. */
static char *string (struct reader *r) {
  if (!takes(r, '"')) return NULL;
  char *whole = host_checked(malloc((size_t)(r->end - r->at) + 1)), *to = whole;
  while (r->at < r->end && *r->at != '"') {
    char c = *r->at++;
    if ((unsigned char)c < 0x20) break;
    if (c != '\\') {
      *to++ = c;
      continue;
    }
    if (r->at == r->end) break;
    static const char from[] = "\"\\/bfnrt", into[] = "\"\\/\b\f\n\r\t";
    c = *r->at++;
    const char *plain = c == '\0' ? NULL : strchr(from, c);
    unsigned one, low;
    if (plain != NULL) *to++ = into[plain - from];
    else {
      if (c != 'u' || !hex4(r, &one) || one == 0) break;
      if (one >= 0xd800 && one < 0xdc00 && r->end - r->at >= 6 && r->at[0] == '\\' && r->at[1] == 'u') {
        r->at += 2;
        if (!hex4(r, &low) || low < 0xdc00 || low > 0xdfff) break;
        one = 0x10000 + ((one - 0xd800) << 10) + (low - 0xdc00);
      }
      if (one >= 0xd800 && one <= 0xdfff) break;
      to = put_character(to, one);
    }
  }
  if (r->at < r->end && *r->at == '"') {
    r->at++;
    *to = '\0';
    return whole;
  }
  free(whole);
  return NULL;
}

static int letter (char c) {
  return c == 'r' ? GIVES_R : c == 'w' ? GIVES_W : c == 'x' ? GIVES_X : c == 'c' ? GIVES_C : c == 'd' ? GIVES_D : 0;
}

/* Returns true if `path` begins with a slash, ends with none, and has no part
 * that is empty, `.` or `..`. */
static bool plain_path (const char *path) {
  if (strcmp(path, "/") == 0) return true;
  if (path[0] != '/') return false;
  for (const char *at = path; *at == '/';) {
    size_t length = strcspn(++at, "/");
    if (length == 0 || (length == 1 && at[0] == '.') || (length == 2 && at[0] == '.' && at[1] == '.')) return false;
    at += length;
  }
  return true;
}

/* Reads `{"path": ..., "letters": ...}`, with letters among `most`. */
static bool grant (struct reader *r, struct granted *out, unsigned most) {
  bool lettered = false;
  *out = (struct granted){0};
  if (!takes(r, '{')) return false;
  do {
    char *name = string(r), *value = name != NULL && takes(r, ':') ? string(r) : NULL;
    bool known = value != NULL;
    if (known && strcmp(name, "path") == 0 && out->path == NULL && plain_path(value)) {
      out->path = value;
      value = NULL;
    } else if (known && strcmp(name, "letters") == 0 && !lettered) {
      lettered = true;
      for (const char *at = value; *at != '\0'; at++) {
        unsigned one = (unsigned)letter(*at);
        known = known && (one & most) != 0;
        out->letters |= one;
      }
    } else known = false;
    free(name);
    free(value);
    if (!known) return false;
  } while (takes(r, ','));
  return takes(r, '}') && out->path != NULL && lettered;
}

static bool grants (struct reader *r, struct granted **list, size_t *count, unsigned most) {
  if (*list != NULL || !takes(r, '[')) return false;
  if (takes(r, ']')) return true;
  do {
    *list = host_checked(realloc(*list, (*count + 1) * sizeof **list));
    if (!grant(r, &(*list)[(*count)++], most)) return false;
  } while (takes(r, ','));
  return takes(r, ']');
}

static bool strings (struct reader *r, char ***list, size_t *count) {
  if (*list != NULL || !takes(r, '[')) return false;
  if (takes(r, ']')) return true;
  do {
    char *one = string(r);
    if (one == NULL) return false;
    *list = host_checked(realloc(*list, (*count + 1) * sizeof **list));
    (*list)[(*count)++] = one;
  } while (takes(r, ','));
  return takes(r, ']');
}

static bool member (struct reader *r, struct policy *policy) {
  char *name = string(r), **calls = NULL;
  size_t count = 0;
  bool known = name != NULL && takes(r, ':');
  if (known && strcmp(name, "paths") == 0)
    known = grants(r, &policy->paths, &policy->path_count, GIVES_R | GIVES_W | GIVES_X | GIVES_C | GIVES_D);
  else if (known && strcmp(name, "caps") == 0) known = grants(r, &policy->caps, &policy->cap_count, GIVES_R | GIVES_X);
  else if (known && strcmp(name, "connect") == 0) known = strings(r, &policy->connect, &policy->connect_count);
  else if (known && strcmp(name, "mounts") == 0) known = policy->rooted = !policy->rooted && strings(r, &policy->mounts, &policy->mount_count);
  else if (known && strcmp(name, "calls") == 0) {
    known = strings(r, &calls, &count);
    for (size_t i = 0; i < count; i++) {
      if (strcmp(calls[i], "fork") == 0) policy->fork = true;
      else if (strcmp(calls[i], "fattr") == 0) policy->fattr = true;
      else known = false;
      free(calls[i]);
    }
    free(calls);
  } else known = false;
  free(name);
  return known;
}

struct policy *host_policy_read (const char *text, size_t length) {
  struct reader r = { text, text + length };
  struct policy *policy = host_checked(calloc(1, sizeof *policy));
  bool whole = takes(&r, '{');
  if (whole && !takes(&r, '}')) {
    do whole = member(&r, policy); while (whole && takes(&r, ','));
    whole = whole && takes(&r, '}');
  }
  /* Nothing but space may follow, and `takes` leaves that behind. */
  if (whole && !takes(&r, '\0') && r.at == r.end) return policy;
  host_policy_free(policy);
  return NULL;
}

void host_policy_free (struct policy *policy) {
  for (size_t i = 0; i < policy->path_count; i++) free(policy->paths[i].path);
  for (size_t i = 0; i < policy->cap_count; i++) free(policy->caps[i].path);
  for (size_t i = 0; i < policy->connect_count; i++) free(policy->connect[i]);
  for (size_t i = 0; i < policy->mount_count; i++) free(policy->mounts[i]);
  free(policy->mounts);
  free(policy->paths);
  free(policy->caps);
  free(policy->connect);
  free(policy->program);
  free(policy);
}

/* Returns true if the path `at` is `above` or beneath it. */
static bool within (const char *at, const char *above) {
  size_t length = strlen(above);
  if (length == 1) return true;
  return strncmp(at, above, length) == 0 && (at[length] == '\0' || at[length] == '/');
}

/* Returns true if `path` is the database at `of`, or what SQLite has beside
 * it: its journal, its log and the index of that, and the locks of a volume's files
 * (cosmic/volume.tl). */
static bool beside (const char *path, const char *of) {
  size_t length = strlen(of);
  if (strncmp(path, of, length) != 0) return false;
  path += length;
  return *path == '\0' || strcmp(path, "-journal") == 0 || strcmp(path, "-wal") == 0 || strcmp(path, "-shm") == 0
    || (strncmp(path, "-lock-", 6) == 0 && strchr(path, '/') == NULL);
}

/* Returns true if an entry with no letters, between `above` and `path`, takes
 * away what one at `above` gives. */
static bool covered (const struct policy *policy, const char *path, const char *above) {
  for (size_t i = 0; i < policy->path_count; i++) {
    const struct granted *one = &policy->paths[i];
    if (one->letters == 0 && within(path, one->path) && within(one->path, above) && strcmp(one->path, above) != 0) return true;
  }
  return false;
}

/* Returns true if the policy gives all of `letters` at `path`; with
 * `strictly`, only a grant of a directory above `path` counts. */
bool host_policy_gives (const struct policy *policy, const char *path, unsigned letters, bool strictly) {
  unsigned given = 0;
  for (size_t i = 0; i < policy->path_count; i++) {
    const struct granted *one = &policy->paths[i];
    if (within(path, one->path) && !(strictly && strcmp(path, one->path) == 0) && !covered(policy, path, one->path)) given |= one->letters;
  }
  for (size_t i = 0; i < policy->cap_count; i++) if (within(path, policy->caps[i].path)) given &= policy->caps[i].letters;
  for (size_t i = 0; i < policy->path_count; i++)
    if ((policy->paths[i].letters & GIVES_D) != 0 && beside(path, policy->paths[i].path)) given |= GIVES_R | GIVES_W | GIVES_C;
  return (letters & ~given) == 0;
}

/* Returns true if what is at `path` may be made, removed or renamed: it holds
 * no cap, and, if it is a directory that is renamed, no grant. */
bool host_policy_changes (const struct policy *policy, const char *path, bool renamed) {
  if (!host_policy_gives(policy, path, GIVES_C, true)) return false;
  for (size_t i = 0; i < policy->cap_count; i++)
    if (strcmp(policy->caps[i].path, path) != 0 && within(policy->caps[i].path, path)) return false;
  for (size_t i = 0; renamed && i < policy->path_count; i++)
    if (strcmp(policy->paths[i].path, path) != 0 && within(policy->paths[i].path, path)) return false;
  return true;
}

/* Reads one number of an address as a browser does: 0x begins base 16, and 0
 * base 8. */
static bool number (const char *at, size_t length, uint64_t *out) {
  int base = 10;
  if (length >= 2 && at[0] == '0' && (at[1] | 32) == 'x') {
    base = 16;
    at += 2;
    length -= 2;
  } else if (length >= 2 && at[0] == '0') base = 8;
  *out = 0;
  for (size_t i = 0; i < length; i++) {
    char c = (char)(at[i] | (at[i] >= 'A' ? 32 : 0));
    int digit = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : 99;
    if (digit >= base || *out > UINT32_MAX) return false;
    *out = *out * (unsigned)base + (unsigned)digit;
  }
  return true;
}

/* Puts the host of `length` bytes at `from` in the one form that a browser
 * gives it: small letters, an address in its usual form, and no dot last. */
static bool plain_host (const char *from, size_t length, char to[256]) {
  if (length == 0 || length > 253) return false;
  if (from[0] == '[') {
    char inner[64];
    unsigned char address[16];
    if (length < 4 || length - 2 >= sizeof inner || from[length - 1] != ']') return false;
    memcpy(inner, from + 1, length - 2);
    inner[length - 2] = '\0';
    if (inet_pton(AF_INET6, inner, address) != 1 || inet_ntop(AF_INET6, address, inner, sizeof inner) == NULL) return false;
    snprintf(to, 256, "[%s]", inner);
    return true;
  }
  if (from[length - 1] == '.') length--;
  size_t last = 0, dots = 0;
  for (size_t i = 0; i < length; i++) {
    unsigned char c = (unsigned char)from[i];
    if (c == '.') {
      /* No part is empty. */
      if (i == last) return false;
      last = i + 1;
      dots++;
    } else if (!(isascii(c) && (isalnum(c) || c == '-'))) return false;
    to[i] = (char)tolower(c);
  }
  if (last == length) return false;
  to[length] = '\0';
  /* A last part that is a number makes all of it an address. */
  uint64_t part, whole = 0;
  bool digits = strspn(to + last, "0123456789") == length - last;
  if (!digits && !(to[last] == '0' && to[last + 1] == 'x' && number(to + last, length - last, &part))) return true;
  if (dots > 3) return false;
  const char *at = to;
  for (size_t i = 0; i <= dots; i++) {
    size_t size = strcspn(at, ".");
    if (!number(at, size, &part)) return false;
    /* The last part holds all the bytes that are left. */
    unsigned bits = i < dots ? 8 : (unsigned)(8 * (4 - dots));
    if (part >> bits != 0) return false;
    whole = whole << bits | part;
    at += size + 1;
  }
  snprintf(to, 256, "%u.%u.%u.%u", (unsigned)(whole >> 24), (unsigned)(whole >> 16 & 255), (unsigned)(whole >> 8 & 255), (unsigned)(whole & 255));
  return true;
}

static bool plain_port (const char *at, size_t length, int *port) {
  *port = 0;
  if (length == 0 || length > 5) return false;
  for (size_t i = 0; i < length; i++) {
    if (at[i] < '0' || at[i] > '9') return false;
    *port = *port * 10 + (at[i] - '0');
  }
  return *port > 0 && *port <= 65535;
}

bool host_reached (const char *url, char host[256], int *port, char sent[PATH_MOST]) {
  size_t scheme = strcspn(url, ":");
  bool secure = strncmp(url, "wss:", 4) == 0, socket = secure || strncmp(url, "ws:", 3) == 0;
  if (!socket && strncmp(url, "tcp:", 4) != 0 && strncmp(url, "tls:", 4) != 0) return false;
  const char *from = url + scheme + 1;
  if (socket) {
    if (strncmp(from, "//", 2) != 0) return false;
    from += 2;
  }
  size_t length = socket ? strcspn(from, "/?#") : strlen(from), named = length;
  const char *rest = from + length;
  for (size_t i = length; i > 0 && from[i - 1] != ']'; i--) if (from[i - 1] == ':') { named = i - 1; break; }
  *port = secure ? 443 : 80;
  if (named < length ? !plain_port(from + named + 1, length - named - 1, port) : !socket) return false;
  if (!plain_host(from, named, host)) return false;
  char other[8] = "";
  if (*port != (secure ? 443 : 80)) snprintf(other, sizeof other, ":%d", *port);
  int size = socket ? snprintf(sent, PATH_MOST, "%.*s//%s%s%s%s", (int)scheme + 1, url, host, other, *rest == '/' ? "" : "/", rest)
                    : snprintf(sent, PATH_MOST, "%.*s%s:%d", (int)scheme + 1, url, host, *port);
  return size > 0 && size < PATH_MOST;
}

/* Returns true if the policy grants a connection to `host`, in the form of
 * [`plain_host`], at `port`. `*` is every name and no address, and does not
 * count where the host must be `named`. */
bool host_policy_reaches (const struct policy *policy, const char *host, int port, bool named) {
  size_t length = strlen(host);
  bool bare = host[0] == '[' || strspn(host, "0123456789.") == length || strcmp(host, "localhost") == 0 ||
    (length > 10 && strcmp(host + length - 10, ".localhost") == 0);
  for (size_t i = 0; i < policy->connect_count; i++) {
    const char *one = policy->connect[i], *colon = strrchr(one, ':');
    int to;
    char plain[256];
    if (colon == NULL || (strcmp(colon, ":*") != 0 && !(plain_port(colon + 1, strlen(colon + 1), &to) && to == port))) continue;
    if (colon - one == 1 && one[0] == '*') {
      if (!bare && !named) return true;
    } else if (plain_host(one, (size_t)(colon - one), plain) && strcmp(plain, host) == 0) return true;
  }
  return false;
}

bool host_policy_parts (const struct policy *policy, const char *url, struct bytes *parts) {
  bool whole = false;
  for (size_t i = 0; i < policy->mount_count; i++) {
    const char *one = policy->mounts[i], *end = strchr(one, '\n');
    if (end == NULL) continue;
    char at[PATH_MOST], host[256], sent[PATH_MOST];
    int port;
    size_t length = (size_t)snprintf(at, sizeof at, "%.*s", (int)(end - one), one);
    if (length >= sizeof at) continue;
    one = at;
    if (host_reached(at, host, &port, sent)) {
      one = sent;
      length = strlen(sent);
    }
    bool same = strncmp(url, one, length) == 0 && (url[length] == '\0' || (strncmp(one, "unix:", 5) == 0 && (url[length] == '/' || length == 6)));
    if (!same) continue;
    host_puts(parts, end + 1, strlen(end + 1) + 1);
    whole = whole || strcmp(end + 1, "/") == 0;
  }
  return whole;
}

void host_policy_grant (struct policy *policy, const char *target) {
  policy->connect = host_checked(realloc(policy->connect, (policy->connect_count + 1) * sizeof *policy->connect));
  policy->connect[policy->connect_count++] = host_copied(target);
}
