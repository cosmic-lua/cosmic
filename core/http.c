/* O_CLOEXEC is POSIX.1-2008, which -std=c11 hides without asking for it;
 * Darwin then hides its own extensions unless asked for them too. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

/* An HTTP/HTTPS client over curl easy handles, all driven by one curl
 * multi handle per process -- see cosmic/http/init.tl for the typed API this
 * backs and the doc comment there for the shape callers see. Sharing
 * the multi handle shares its connection pool, DNS cache and TLS
 * session cache, so a second request to the same host reuses the first
 * one's connection.
 *
 * Lua never runs inside a curl callback: the callbacks only copy bytes
 * into plain C buffers and return plain integers, exactly like
 * core/sqlite.c's callbacks touch no Lua state either. Every call that
 * drives curl happens from a binding (`open`, `read`, `close`), between
 * bytecode instructions, so a `luaL_error` there unwinds ordinary Lua
 * frames only.
 *
 * `open` drives the transfer until the final response's headers are
 * known. They are final at the blank line ending a header block that is
 * neither a 1xx's nor a redirect curl follows itself ([`header_cb`]), or
 * else once curl hands over the first byte of a body or the whole
 * transfer is over. The status and headers are then read from curl
 * (CURLINFO_RESPONSE_CODE, and the header API's last request) rather
 * than parsed here. Nothing drives the transfer further until `read`
 * does; the write callback bounds what one drive can buffer by pausing
 * the transfer once more than ~1 MiB is unread, and `read` resumes it
 * once the buffer drains below that. */

#include "http.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <curl/curl.h>

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include "check.h"
#include "crypto.h"
#include "errnos.h"
#include "fail.h"
#include "fault.h"
#include "memory.h"
#include "meta.h"
#include "process.h"
#include "retry.h"
#include "socket.h"
#include "tls.h"

#define HANDLE_TYPE "cosmic.http.handle"

/* Above this many buffered, unread body bytes, the write callback
 * pauses the transfer instead of growing the buffer further. */
#define BODY_PAUSE_THRESHOLD (1024 * 1024)

/* The defaults `open` applies unless its options say otherwise: give up
 * on a connection not made within 30 s, and on a transfer that moves
 * less than 1 byte/s for 60 s straight. */
#define DEFAULT_CONNECT_TIMEOUT_MS 30000
#define DEFAULT_LOW_SPEED_BYTES 1
#define DEFAULT_LOW_SPEED_SECONDS 60

/* The largest values curl takes as given rather than clamps: it caps
 * CURLOPT_MAXREDIRS at 0x7fff and CURLOPT_LOW_SPEED_TIME at USHRT_MAX
 * without a word, so `open` refuses anything above them instead. */
#define MAX_REDIRECTS 0x7fff
#define MAX_LOW_SPEED_SECONDS USHRT_MAX

/* The most bytes of a request's head the scripted transport reads to
 * find where its body ends. */
#define SCRIPT_HEAD_MAX 8192

/* One scripted connection's far end (-1 until curl opens it, and again
 * once curl closes its own), its canned reply, and how much of that
 * is written; and how far the first request curl sends on it has come,
 * since the reply waits until that request is whole: its head, read
 * into `head` up to its blank line, then its body, by Content-Length
 * (`body_left`) or to a chunked body's last chunk (`last` holds the
 * stream's latest bytes to find it). */
struct scripted {
  int fd;
  char *reply;
  size_t reply_len;
  size_t written;
  char head[SCRIPT_HEAD_MAX];
  size_t head_len;
  int head_done;
  int chunked;
  unsigned long long body_left;
  char last[5];
  int whole;
};

/* The value of header `name` (with its colon) in `head`, a request's
 * head ending in its blank line, as a pointer into it; NULL where it is
 * not there. */
static const char *script_header (const char *head, const char *name) {
  size_t n = strlen(name);
  for (const char *line = strstr(head, "\r\n"); line != NULL; line = strstr(line + 2, "\r\n")) {
    if (strncasecmp(line + 2, name, n) == 0) {
      const char *value = line + 2 + n;
      while (*value == ' ' || *value == '\t') value++;
      return value;
    }
  }
  return NULL;
}

/* Takes `len` bytes curl sent on `c` into the tally of its first
 * request, setting `whole` once that request has all come: a reply
 * curl reads before then ends the transfer, and the rest of the
 * request goes unsent; a reply meant to come mid-upload (an early 413)
 * comes after it all. A request that waits for `100 Continue` is
 * whole at its head, since its body waits for the reply, and bytes that
 * begin no HTTP request (a TLS handshake) at their first. */
static void script_tally (struct scripted *c, const char *bytes, size_t len) {
  size_t i = 0;
  while (i < len && !c->whole) {
    if (!c->head_done) {
      /* No HTTP request (a TLS ClientHello) is replied to at once. */
      if (c->head_len == SCRIPT_HEAD_MAX - 1 || (c->head_len == 0 && (bytes[i] < 'A' || bytes[i] > 'Z'))) {
        c->whole = 1;
        return;
      }
      c->head[c->head_len++] = bytes[i++];
      c->head[c->head_len] = '\0';
      if (c->head_len < 4 || memcmp(c->head + c->head_len - 4, "\r\n\r\n", 4) != 0) continue;
      c->head_done = 1;
      const char *expect = script_header(c->head, "Expect:");
      const char *te = script_header(c->head, "Transfer-Encoding:");
      const char *length = script_header(c->head, "Content-Length:");
      if (expect != NULL && strncasecmp(expect, "100-continue", 12) == 0) {
        c->whole = 1;
      } else if (te != NULL && strncasecmp(te, "chunked", 7) == 0) {
        c->chunked = 1;
      } else if (length != NULL) {
        errno = 0;
        c->body_left = isdigit((unsigned char)*length) ? strtoull(length, NULL, 10) : 0;
        /* A length no client sends is replied to at once, not waited on. */
        c->whole = c->body_left == 0 || errno == ERANGE;
      } else {
        c->whole = 1;
      }
    } else if (c->chunked) {
      memmove(c->last, c->last + 1, sizeof c->last - 1);
      c->last[sizeof c->last - 1] = bytes[i++];
      /* The last chunk and an empty trailer, found in the raw stream:
       * best effort, as chunk data ending so would end it early, and the
       * reply would then go as it did before the hold. */
      if (memcmp(c->last, "0\r\n\r\n", 5) == 0) c->whole = 1;
    } else {
      size_t take = len - i;
      if ((unsigned long long)take > c->body_left) take = (size_t)c->body_left;
      c->body_left -= take;
      i += take;
      if (c->body_left == 0) c->whole = 1;
    }
  }
}

/* The test-only transport `opts.script` asks for: each connection curl
 * opens is one end of a fresh socketpair, whose other end replays the
 * next canned reply and records whatever curl sends. Every live script
 * is on one list, since driving any transfer drives them all. */
struct script {
  struct script *next;
  struct script **prev_next;
  struct scripted *conns;
  size_t count;
  size_t opened;
  char *sent;
  size_t sent_len;
  size_t sent_cap;
  int sent_lost; /* recording what curl sent ran out of memory */
};

/* The most connections of a `dial` transfer opened and not yet handed
 * over by `dials`: cosmic.http takes them after every pump, so one is
 * the most a transfer holds; past these curl's connection fails. */
#define MAX_DIALS 8

/* One connection of a `dial` transfer: the far end of the socketpair
 * curl holds the other end of, nonblocking and closed on exec (-1 once
 * handed over), and the host (allocated, as the URL names it, an IPv6
 * one without brackets) and port it is for. */
struct dialed {
  int fd;
  char *host;
  long port;
  curl_off_t id; /* curl's connection id */
};

struct transfer {
  CURL *easy;
  struct curl_slist *request_headers;
  /* `request_headers` but those [`crosses_origin`] refuses, for every
   * hop once a redirect leaves the origin. */
  struct curl_slist *redirect_headers;
  int pinned;   /* `opts.pin` names the key of the request's origin */
  int dropping; /* a request header is one [`crosses_origin`] refuses */
  int stripped;    /* the hops from here on go with `redirect_headers` */
  struct curl_slist *connect_to;
  struct script *script;
  /* `dial`: each connection curl opens is one end of a socketpair
   * ([`dial_socket`]), whose other end waits here, with the host and
   * port the connection is for, until `dials` hands it to cosmic.http
   * to carry over a connection of the caller's. */
  struct dialed dials[MAX_DIALS];
  size_t dial_count;
  char errbuf[CURL_ERROR_SIZE];

  char *body;
  size_t body_len;
  size_t body_cap;

  /* `body_stream`: curl reads the request's body from `upload_fd`, one
   * end of a socketpair (nonblocking, -1 once closed), whose other end,
   * `upload_peer`, `body_socket` hands to the caller to write the body
   * into and close at its end (-1 once handed over). A read with nothing
   * there pauses the send (`upload_paused`) until the pump finds the
   * socket readable. `upload_failed`: the caller's body failed, so its
   * end is no clean end of the body. The transfers with one are linked
   * through `upload_next` for the pump. */
  int upload_fd;
  int upload_peer;
  int upload_paused;
  int upload_failed;
  struct transfer *upload_next;
  struct transfer **upload_prev_next;

  int ready;  /* the final response's headers are known, or it is over */
  int headed; /* the final response's header block has ended */
  int follow; /* curl follows a redirect's Location itself */
  /* The caller holds the thread through `open` and `read` (`wait`), so a
   * signal is its to end them on; a task's run says what a signal means
   * there, as it does for a socket's waits. */
  int blocking;
  /* The request's body goes again on a followed 307 or 308, and on a
   * 301 or 302 too when `keeps_body` (a method curl sends as a custom
   * one, [`set_method`]). */
  int sends_body;
  int keeps_body;
  /* The body is read from `upload_fd`: it cannot be sent again. */
  int streams_body;
  /* Why the transfer was stopped, in place of curl's words; NULL when
   * it was not. */
  const char *refusal;
  int paused; /* the write callback paused the transfer */
  int done;   /* curl_multi says the transfer is over */
  int closed; /* close() (or __gc) has run */
  /* What [`verify_peer`] refused in the chain the handshake verified:
   * each "" when it refused none so. */
  struct cosmic_distrust_note note;
  int chosen; /* trusts the roots `open`'s ca_blob gave, not the store's */
  /* That ca_blob: the handle's second uservalue, alive for as long as
   * curl may call [`use_chosen_roots`]. */
  const char *ca_blob;
  size_t ca_blob_len;
  /* Takes a classical key exchange and TLS 1.2 ([`cosmic_tls_policy`]). */
  int classical;
  CURLcode result;
};

/* ---- once per process ------------------------------------------ */

static int curl_ready;
static CURLM *shared_multi;

/* The connections of `dial` transfers that curl holds open, each by
 * its end of the socketpair and curl's id for it: curl keeps one in its
 * pool past the transfer that opened it, for a later one to reuse, and
 * closes it with [`dial_close`], which moves its id to `closed_dials`
 * for `dials_closed` to hand over. `closed_dials` always has room for
 * every open one, so that closing never allocates. */
struct open_dial {
  curl_socket_t fd;
  curl_off_t id;
};
static struct open_dial *open_dials;
static size_t open_dial_count;
static size_t open_dial_cap;
static curl_off_t *closed_dials;
static size_t closed_dial_count;
static size_t closed_dial_cap;
static struct script *live_scripts;
/* The open transfers whose body is streamed (`upload_fd`). */
static struct transfer *live_uploads;
/* The advice that follows a failure the carried roots may have caused:
 * how to trust more roots, and how to write a copy of this binary, or of
 * a program built with it, that carries newer ones, which it can read
 * from a file when the stale roots cannot reach curl.se. */
#define STALE_ROOTS \
  "the CA roots this binary carries may not include this peer's: " \
  "$SSL_CERT_FILE names more to trust, and `cosmic refresh cacert " \
  "--binary <this program> -o <copy>` writes a copy with newer ones " \
  "(`--cacert <pem>` reads them from a file)"

/* The same advice for a request that trusts fewer roots than the binary
 * carries, as one does by default (cosmic/http/init.tl's
 * [`Http.default_roots`]). */
#define CHOSEN_ROOTS \
  "the CA roots this request trusts do not include this peer's: by default it trusts " \
  "only the minimal roots, and COSMIC_CA_ROOTS=mozilla, `cosmic build --roots mozilla` " \
  "or opts.roots = \"mozilla\" trusts every root this binary carries; opts.ca or " \
  "$SSL_CERT_FILE trusts one more"

static int verify_peer (int ok, X509_STORE_CTX *ctx);

/* The signature algorithms a handshake signs with and verifies a
 * peer's with: AWS-LC's defaults less SHA-1 (rsa_pkcs1_sha1,
 * ecdsa_sha1), whose collisions are practical, in AWS-LC's order. Only
 * TLS 1.2 would agree on SHA-1; TLS 1.3 never does. ML-DSA is selectable
 * in TLS 1.3 alone. Ed25519 is signed with but, as AWS-LC's default,
 * not verified: no carried root issues it. */
static const uint16_t sign_algorithms[] = {
  SSL_SIGN_ED25519,
  SSL_SIGN_ECDSA_SECP256R1_SHA256, SSL_SIGN_RSA_PSS_RSAE_SHA256,
  SSL_SIGN_RSA_PKCS1_SHA256, SSL_SIGN_ECDSA_SECP384R1_SHA384,
  SSL_SIGN_RSA_PSS_RSAE_SHA384, SSL_SIGN_RSA_PKCS1_SHA384,
  SSL_SIGN_ECDSA_SECP521R1_SHA512, SSL_SIGN_RSA_PSS_RSAE_SHA512,
  SSL_SIGN_RSA_PKCS1_SHA512, SSL_SIGN_MLDSA44, SSL_SIGN_MLDSA65,
  SSL_SIGN_MLDSA87,
};
static const uint16_t verify_algorithms[] = {
  SSL_SIGN_ECDSA_SECP256R1_SHA256, SSL_SIGN_RSA_PSS_RSAE_SHA256,
  SSL_SIGN_RSA_PKCS1_SHA256, SSL_SIGN_ECDSA_SECP384R1_SHA384,
  SSL_SIGN_RSA_PSS_RSAE_SHA384, SSL_SIGN_RSA_PKCS1_SHA384,
  SSL_SIGN_ECDSA_SECP521R1_SHA512, SSL_SIGN_RSA_PSS_RSAE_SHA512,
  SSL_SIGN_RSA_PKCS1_SHA512, SSL_SIGN_MLDSA44, SSL_SIGN_MLDSA65,
  SSL_SIGN_MLDSA87,
};

bool cosmic_tls_policy (SSL_CTX *ctx, bool classical) {
  SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE);
  return SSL_CTX_set_min_proto_version(
             ctx, classical ? TLS1_2_VERSION : TLS1_3_VERSION) == 1 &&
         SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) == 1 &&
         SSL_CTX_set1_groups_list(ctx, classical ? COSMIC_TLS_GROUPS
                                                 : COSMIC_TLS_HYBRID_GROUPS) == 1 &&
         SSL_CTX_set_ciphersuites(ctx, COSMIC_TLS13_CIPHERS) == 1 &&
         SSL_CTX_set_strict_cipher_list(ctx, COSMIC_TLS12_CIPHERS) == 1 &&
         SSL_CTX_set_signing_algorithm_prefs(
             ctx, sign_algorithms,
             sizeof sign_algorithms / sizeof sign_algorithms[0]) == 1 &&
         SSL_CTX_set_verify_algorithm_prefs(
             ctx, verify_algorithms,
             sizeof verify_algorithms / sizeof verify_algorithms[0]) == 1;
}

bool cosmic_tls_refused_classical (const char *words) {
  /* The reasons as AWS-LC names them, which core/tls.c words in lower
   * case with spaces and curl leaves in capitals with underscores. */
  static const char *const reasons[] = {
    "no shared group", "unsupported protocol", "wrong curve",
    "no supported versions enabled", "sslv3 alert handshake failure",
    "tlsv1 alert protocol version", "tlsv1 alert internal error",
    "sslv3 alert illegal parameter", "unexpected eof",
  };
  char plain[CURL_ERROR_SIZE];
  size_t i = 0;
  for (; words[i] != '\0' && i + 1 < sizeof plain; i++) {
    char c = words[i];
    if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    plain[i] = c == '_' ? ' ' : c;
  }
  plain[i] = '\0';
  for (size_t r = 0; r < sizeof reasons / sizeof reasons[0]; r++) {
    if (strstr(plain, reasons[r]) != NULL) return true;
  }
  return false;
}

static struct transfer *transfer_of (CURL *easy);

/* What every TLS connection of a transfer gets on its SSL_CTX, from the
 * CURLOPT_SSL_CTX_FUNCTION ([`use_chosen_roots`] or [`use_roots`]) that
 * curl's OpenSSL backend calls with the context of each TLS connection it
 * sets up, the origin's or a proxy's, before the handshake. It sets
 * cosmic's TLS policy ([`cosmic_tls_policy`]), and has the chain the peer
 * sends checked against Mozilla's distrust dates, OneCRL and the name the
 * client asked for too ([`verify_peer`]), which find the transfer through
 * the context's app data.
 *
 * curl itself leaves the mode at SSL_VERIFY_NONE and judges the chain
 * once the handshake is over. SSL_VERIFY_PEER ends the handshake the
 * moment the peer's chain is refused instead, before any key exchange:
 * cosmic never turns verification off, and curl reads the same verify
 * result either way ([`push_transfer_error`]). */
static CURLcode use_policy (CURL *easy, SSL_CTX *ssl_ctx) {
  struct transfer *t = transfer_of(easy);
  if (!cosmic_tls_policy(ssl_ctx, t != NULL && t->classical)) {
    return CURLE_SSL_CIPHER;
  }
  SSL_CTX_set_app_data(ssl_ctx, easy);
  SSL_CTX_set_verify(ssl_ctx, SSL_VERIFY_PEER, verify_peer);
  return CURLE_OK;
}

/* The CURLOPT_SSL_CTX_FUNCTION of a transfer that chose its roots
 * (`ca_blob`): the peer is verified against a store of those roots
 * alone, read once for every transfer that names the same bytes
 * (core/trust.c's `cosmic_trust_chosen_store`). curl puts no store of
 * its own on the context of a transfer with this callback
 * (patch/curl/03): it keeps the blob only to key connection reuse and
 * TLS session resumption. A transfer whose roots cannot be read makes
 * no connection. */
static CURLcode use_chosen_roots (CURL *easy, void *ssl_ctx, void *data) {
  (void)data;
  struct transfer *t = transfer_of(easy);
  X509_STORE *chosen = t != NULL && t->ca_blob != NULL ?
    cosmic_trust_chosen_store(t->ca_blob, t->ca_blob_len) : NULL;
  if (chosen == NULL) return CURLE_SSL_CACERT_BADFILE;
  SSL_CTX_set_cert_store(ssl_ctx, chosen);
  return use_policy(easy, ssl_ctx);
}

/* The CURLOPT_SSL_CTX_FUNCTION of every other transfer: the peer is
 * verified against the trust store. No CRL, as cosmic sets no
 * CURLOPT_CRLFILE. */
static CURLcode use_roots (CURL *easy, void *ssl_ctx, void *data) {
  (void)data;
  X509_STORE *roots = cosmic_trust_store();
  X509_STORE_up_ref(roots);
  SSL_CTX_set_cert_store(ssl_ctx, roots);
  return use_policy(easy, ssl_ctx);
}

/* Initializes curl, the trust store and the shared multi handle, the
 * first time any request needs them. Returns NULL, or why not. Each
 * piece is made once: a later call after a failure picks up where the
 * last one stopped, so nothing made is leaked or made twice. */
static const char *http_ready (lua_State *L) {
  if (shared_multi != NULL) return NULL;
  if (!curl_ready) {
    /* curl's TLS backend opens the file named by SSLKEYLOGFILE, in its
     * global init and nowhere else, and logs every session secret to
     * it. A program that inherits the variable must not leak its
     * connections that way, so curl starts without it and the variable
     * is put back for the children this program starts; where there is
     * no memory to keep a copy, it stays unset. */
    const char *keylog = getenv("SSLKEYLOGFILE");
    char *kept = keylog != NULL ? strdup(keylog) : NULL;
    if (keylog != NULL) unsetenv("SSLKEYLOGFILE");
    CURLcode started = curl_global_init(CURL_GLOBAL_DEFAULT);
    if (kept != NULL) {
      setenv("SSLKEYLOGFILE", kept, 1);
      free(kept);
    }
    if (started != CURLE_OK) {
      return "curl_global_init failed";
    }
    curl_ready = 1;
  }
  const char *untrusting = cosmic_trust_ready(L);
  if (untrusting != NULL) return untrusting;
  shared_multi = COSMIC_FAULT("curl_multi_init") ? NULL : curl_multi_init();
  if (shared_multi == NULL) return "curl_multi_init failed";
  return NULL;
}

/* ---- option helpers: the options table is always at index 2 ------- */

/* An option of the wrong shape -- a wrong Lua type, a non-integer, a
 * value out of range -- is a bug in the caller, so it raises, naming the
 * option; a value of the right shape that cannot be sent (a CR in a
 * header, a method that is no token, a bad URL) is data, which `open`
 * returns as `nil, err`. */
_Noreturn static void bad_option (lua_State *L, const char *key,
                                  const char *want) {
  luaL_error(L, "http: opts.%s must be %s", key, want);
  abort(); /* luaL_error never returns */
}

/* Pushes opts[key] and returns it, or NULL when it is nil; anything but
 * a string raises. The value stays on the stack, which is what keeps
 * the returned pointer valid for the rest of `open`. */
static const char *opt_string (lua_State *L, const char *key, size_t *len) {
  lua_getfield(L, 2, key);
  *len = 0;
  if (lua_isnil(L, -1)) return NULL;
  if (lua_type(L, -1) != LUA_TSTRING) bad_option(L, key, "a string");
  return lua_tolstring(L, -1, len);
}

/* Pushes opts[key], which must be nil or a table. */
static int opt_table (lua_State *L, const char *key) {
  lua_getfield(L, 2, key);
  if (lua_isnil(L, -1)) return 0;
  if (lua_type(L, -1) != LUA_TTABLE) bad_option(L, key, "a table");
  return 1;
}

/* opts[key] as a long in [0, max], or `fallback` when it is nil. Only a
 * number with an integer value will do: a string is not coerced, and a
 * negative or oversized value raises rather than reaching curl, which
 * would refuse or clamp it without a word. */
static long opt_integer (lua_State *L, const char *key, long fallback,
                         lua_Integer max) {
  lua_getfield(L, 2, key);
  lua_Integer v = fallback;
  if (!lua_isnil(L, -1)) {
    int ok = 0;
    if (lua_type(L, -1) == LUA_TNUMBER) v = lua_tointegerx(L, -1, &ok);
    if (!ok) bad_option(L, key, "an integer");
    if (v < 0 || v > max) {
      luaL_error(L, "http: opts.%s must be between 0 and %I", key, max);
    }
  }
  lua_pop(L, 1);
  return (long)v;
}

/* opts.redirect_protocols, a list of "http" and "https", as the static
 * string curl's CURLOPT_REDIR_PROTOCOLS_STR takes; nil is https alone
 * for a `url` that starts with https, so no redirect downgrades it to
 * plaintext, and both for any other. Any other entry, or a list of the
 * wrong shape or an empty one (curl takes no empty set; `follow = false`
 * is how to take no redirect), raises. */
static const char *opt_redirect_protocols (lua_State *L, const char *url) {
  static const char *const names[] = { NULL, "http", "https", "http,https" };
  const char *want = "a list of one or more of \"http\" and \"https\"";
  lua_getfield(L, 2, "redirect_protocols");
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return strncasecmp(url, "https:", 6) == 0 ? names[2] : names[3];
  }
  if (lua_type(L, -1) != LUA_TTABLE) bad_option(L, "redirect_protocols", want);
  int allowed = 0;
  lua_Unsigned count = lua_rawlen(L, -1);
  for (lua_Unsigned i = 1; i <= count; i++) {
    lua_rawgeti(L, -1, (lua_Integer)i);
    size_t length = 0;
    const char *name = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &length) : NULL;
    if (name != NULL && length == 4 && memcmp(name, "http", 4) == 0) allowed |= 1;
    else if (name != NULL && length == 5 && memcmp(name, "https", 5) == 0) allowed |= 2;
    else bad_option(L, "redirect_protocols", want);
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  if (allowed == 0) bad_option(L, "redirect_protocols", want);
  return names[allowed];
}

static int opt_boolean (lua_State *L, const char *key, int fallback) {
  lua_getfield(L, 2, key);
  int v = fallback;
  if (!lua_isnil(L, -1)) {
    if (!lua_isboolean(L, -1)) bad_option(L, key, "a boolean");
    v = lua_toboolean(L, -1);
  }
  lua_pop(L, 1);
  return v;
}

/* ---- the scripted transport (tests only) ------------------------- */

/* Records bytes curl sent. Once memory runs out the record has a hole
 * in it, so it stops there and `sent` raises rather than return it. */
static void sent_append (struct script *s, const char *bytes, size_t len) {
  if (s->sent_lost) return;
  if (s->sent_len + len > s->sent_cap) {
    size_t want = s->sent_cap == 0 ? 4096 : s->sent_cap * 2;
    while (want < s->sent_len + len) want *= 2;
    char *grown = cosmic_realloc(s->sent, want);
    if (grown == NULL) {
      s->sent_lost = 1;
      return;
    }
    s->sent = grown;
    s->sent_cap = want;
  }
  memcpy(s->sent + s->sent_len, bytes, len);
  s->sent_len += len;
}

/* Moves bytes both ways on every far end without blocking: records
 * what curl sent, writes as much of the canned reply as fits once the
 * request it answers is whole, and
 * shuts the far end for writing once the whole reply is out, which is
 * how curl sees the server end the response. */
static void script_step (struct script *s) {
  for (size_t i = 0; i < s->opened; i++) {
    struct scripted *c = &s->conns[i];
    if (c->fd < 0) continue;
    char buf[65536];
    ssize_t got;
    while ((got = recv(c->fd, buf, sizeof buf, 0)) > 0) {
      sent_append(s, buf, (size_t)got);
      script_tally(c, buf, (size_t)got);
    }
    int curl_closed = got == 0;
    while (!curl_closed && c->whole && c->written < c->reply_len) {
#ifdef MSG_NOSIGNAL
      ssize_t put = send(c->fd, c->reply + c->written,
                         c->reply_len - c->written, MSG_NOSIGNAL);
#else
      ssize_t put = send(c->fd, c->reply + c->written,
                         c->reply_len - c->written, 0);
#endif
      if (put < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
      if (put < 0) {
        curl_closed = 1;
        break;
      }
      c->written += (size_t)put;
      if (c->written == c->reply_len) shutdown(c->fd, SHUT_WR);
    }
    if (curl_closed) {
      close(c->fd);
      c->fd = -1;
    }
  }
}

/* The CURLOPT_OPENSOCKETFUNCTION of a scripted transfer: hands curl one
 * end of a new socketpair and keeps the other as the next connection's
 * far end, or fails the connection once every canned reply is used. */
static curl_socket_t script_socket (void *clientp, curlsocktype purpose,
                                    struct curl_sockaddr *address) {
  (void)purpose;
  (void)address;
  struct script *s = clientp;
  int fds[2];
  if (s->opened == s->count ||
      socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
    return CURL_SOCKET_BAD;
  }
  fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK);
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);
  fcntl(fds[1], F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
  int on = 1;
  setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
  struct scripted *c = &s->conns[s->opened++];
  c->fd = fds[1];
  if (c->reply_len == 0) shutdown(c->fd, SHUT_WR);
  return fds[0];
}

/* A socketpair is born connected; this tells curl not to connect it. */
static int script_sockopt (void *clientp, curl_socket_t fd,
                           curlsocktype purpose) {
  (void)clientp;
  (void)fd;
  (void)purpose;
  return CURL_SOCKOPT_ALREADY_CONNECTED;
}

/* The host of the URL `t` connects for now, the one a followed
 * redirect named included (curl sets its effective URL before it
 * connects again), allocated, an IPv6 literal without its brackets and
 * with its zone after a `%`, and its port in `*port` (the scheme's
 * default where it names none); NULL where it cannot be read or memory
 * runs out. */
static char *dial_target (struct transfer *t, long *port) {
  const char *url = NULL;
  if (curl_easy_getinfo(t->easy, CURLINFO_EFFECTIVE_URL, &url) != CURLE_OK ||
      url == NULL) {
    return NULL;
  }
  CURLU *u = curl_url();
  if (u == NULL) return NULL;
  char *host = NULL;
  char *zone = NULL;
  char *copy = NULL;
  char *digits = NULL;
  if (curl_url_set(u, CURLUPART_URL, url, 0) == CURLUE_OK &&
      curl_url_get(u, CURLUPART_PORT, &digits, CURLU_DEFAULT_PORT) == CURLUE_OK &&
      curl_url_get(u, CURLUPART_HOST, &host, 0) == CURLUE_OK) {
    *port = strtol(digits, NULL, 10);
    size_t len = strlen(host);
    const char *from = host;
    if (len >= 2 && host[0] == '[' && host[len - 1] == ']') {
      from = host + 1;
      len -= 2;
    }
    (void)curl_url_get(u, CURLUPART_ZONEID, &zone, 0);
    size_t zone_len = zone != NULL ? strlen(zone) + 1 : 0;
    copy = cosmic_malloc(len + zone_len + 1);
    if (copy != NULL) {
      memcpy(copy, from, len);
      if (zone != NULL) {
        copy[len] = '%';
        memcpy(copy + len + 1, zone, zone_len - 1);
      }
      copy[len + zone_len] = '\0';
    }
  }
  curl_free(digits);
  curl_free(zone);
  curl_free(host);
  curl_url_cleanup(u);
  return copy;
}

/* The CURLOPT_OPENSOCKETFUNCTION of a `dial` transfer: hands curl one end
 * of a new socketpair and keeps the other, with the host and port of the
 * URL curl connects for, for `dials` to hand to cosmic.http.
 * CURLOPT_CONNECT_TO points every connection at an address of 127/8,
 * port 0, so curl resolves no name. A URL's own port 0 is refused: the
 * URL would then name the CONNECT_TO address itself, which curl takes
 * for no CONNECT_TO at all, so that its connection could be another
 * request's. */
static curl_socket_t dial_socket (void *clientp, curlsocktype purpose,
                                  struct curl_sockaddr *address) {
  (void)purpose;
  struct transfer *t = clientp;
  if (t->dial_count == MAX_DIALS || address->family != AF_INET) {
    return CURL_SOCKET_BAD;
  }
  /* curl attaches a new connection to its transfer before it opens the
   * connection's socket, so the id is the new connection's. */
  curl_off_t id = -1;
  if (curl_easy_getinfo(t->easy, CURLINFO_CONN_ID, &id) != CURLE_OK ||
      id < 0) {
    return CURL_SOCKET_BAD;
  }
  if (open_dial_count == open_dial_cap) {
    size_t cap = open_dial_cap == 0 ? 8 : open_dial_cap * 2;
    struct open_dial *grown = cosmic_realloc(open_dials, cap * sizeof *grown);
    if (grown == NULL) return CURL_SOCKET_BAD;
    open_dials = grown;
    open_dial_cap = cap;
  }
  if (closed_dial_count + open_dial_count + 1 > closed_dial_cap) {
    size_t cap = (closed_dial_count + open_dial_count + 1) * 2;
    curl_off_t *grown = cosmic_realloc(closed_dials, cap * sizeof *grown);
    if (grown == NULL) return CURL_SOCKET_BAD;
    closed_dials = grown;
    closed_dial_cap = cap;
  }
  long port = 0;
  char *host = dial_target(t, &port);
  if (host == NULL) return CURL_SOCKET_BAD;
  if (port <= 0 || port > 65535) {
    cosmic_free(host);
    return CURL_SOCKET_BAD;
  }
  int fds[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
    cosmic_free(host);
    return CURL_SOCKET_BAD;
  }
  fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK);
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);
  fcntl(fds[1], F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
  int on = 1;
  setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
  struct dialed *d = &t->dials[t->dial_count++];
  d->fd = fds[1];
  d->host = host;
  d->port = port;
  d->id = id;
  open_dials[open_dial_count].fd = fds[0];
  open_dials[open_dial_count].id = id;
  open_dial_count++;
  return fds[0];
}

/* The CURLOPT_CLOSESOCKETFUNCTION of a `dial` transfer, whose
 * connection curl may close long after the transfer is gone (so it
 * takes no transfer): closes curl's end of the socketpair, and moves
 * the connection's id from `open_dials` to `closed_dials`, for
 * cosmic.http to close what it carried the connection over. */
static int dial_close (void *clientp, curl_socket_t fd) {
  (void)clientp;
  for (size_t i = 0; i < open_dial_count; i++) {
    if (open_dials[i].fd != fd) continue;
    closed_dials[closed_dial_count++] = open_dials[i].id;
    open_dials[i] = open_dials[--open_dial_count];
    break;
  }
  /* A run's epoll set may watch the number, which the next file opened
   * can take. */
  cosmic_fd_closed(fd);
  return close(fd);
}

static void script_free (struct script *s);

/* Raises unless opts.script, on the stack top, is a list of strings. */
static void script_check (lua_State *L) {
  lua_Unsigned count = lua_rawlen(L, -1);
  for (lua_Unsigned i = 1; i <= count; i++) {
    int type = lua_rawgeti(L, -1, (lua_Integer)i);
    lua_pop(L, 1);
    if (type != LUA_TSTRING) bad_option(L, "script", "a list of strings");
  }
}

/* Copies opts.script, a list of canned replies script_check passed, off
 * the stack top. Returns NULL when memory runs out. */
static struct script *script_new (lua_State *L) {
  size_t count = (size_t)lua_rawlen(L, -1);
  struct script *s = cosmic_calloc(1, sizeof *s);
  if (s == NULL) return NULL;
  s->conns = cosmic_calloc(count > 0 ? count : 1, sizeof *s->conns);
  if (s->conns == NULL) {
    cosmic_free(s);
    return NULL;
  }
  s->count = count;
  for (size_t i = 0; i < count; i++) s->conns[i].fd = -1;
  s->next = live_scripts;
  s->prev_next = &live_scripts;
  if (live_scripts != NULL) live_scripts->prev_next = &s->next;
  live_scripts = s;
  for (size_t i = 0; i < count; i++) {
    lua_rawgeti(L, -1, (lua_Integer)i + 1);
    size_t len = 0;
    const char *reply = lua_tolstring(L, -1, &len);
    struct scripted *c = &s->conns[i];
    c->reply = cosmic_malloc(len > 0 ? len : 1);
    if (c->reply != NULL) {
      memcpy(c->reply, reply, len);
      c->reply_len = len;
    }
    lua_pop(L, 1);
    if (c->reply == NULL) {
      script_free(s);
      return NULL;
    }
  }
  return s;
}

static void script_free (struct script *s) {
  *s->prev_next = s->next;
  if (s->next != NULL) s->next->prev_next = s->prev_next;
  for (size_t i = 0; i < s->count; i++) {
    if (s->conns[i].fd >= 0) close(s->conns[i].fd);
    cosmic_free(s->conns[i].reply);
  }
  cosmic_free(s->conns);
  cosmic_free(s->sent);
  cosmic_free(s);
}

/* ---- curl callbacks ---------------------------------------------- */

static size_t write_cb (char *ptr, size_t size, size_t nmemb, void *userdata) {
  struct transfer *t = userdata;
  size_t len = size * nmemb;
  if (t->body_len >= BODY_PAUSE_THRESHOLD) {
    t->paused = 1;
    return CURL_WRITEFUNC_PAUSE;
  }
  if (t->body_len + len > t->body_cap) {
    size_t want = t->body_cap == 0 ? 16384 : t->body_cap * 2;
    while (want < t->body_len + len) want *= 2;
    char *grown = cosmic_realloc(t->body, want);
    if (grown == NULL) return 0; /* signals an error to curl */
    t->body = grown;
    t->body_cap = want;
  }
  memcpy(t->body + t->body_len, ptr, len);
  t->body_len += len;
  t->ready = 1;
  return len;
}

/* The read callback of a streamed body: what the caller has written to
 * the socketpair so far, its end at the caller's close, and a pause
 * while it has written nothing more. A caller whose body failed ends it
 * short, which aborts the transfer rather than send what came as all. */
static size_t read_cb (char *buf, size_t size, size_t nitems, void *userdata) {
  struct transfer *t = userdata;
  if (t->upload_fd < 0) return CURL_READFUNC_ABORT;
  for (;;) {
    ssize_t n = read(t->upload_fd, buf, size * nitems);
    if (n > 0) return (size_t)n;
    if (n == 0 && !t->upload_failed) return 0;
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      t->upload_paused = 1;
      return CURL_READFUNC_PAUSE;
    }
    t->refusal = "http: the request's body failed";
    return CURL_READFUNC_ABORT;
  }
}

/* Whether `a` and `b`, two parsed URLs, hold the same `part`. One that
 * cannot be read, a failed allocation included, is no match. */
static bool same_part (CURLU *a, CURLU *b, CURLUPart part) {
  char *x = NULL;
  char *y = NULL;
  bool same = curl_url_get(a, part, &x, CURLU_DEFAULT_PORT) == CURLUE_OK &&
              curl_url_get(b, part, &y, CURLU_DEFAULT_PORT) == CURLUE_OK &&
              strcasecmp(x, y) == 0;
  curl_free(x);
  curl_free(y);
  return same;
}

/* Whether `a` and `b`, two parsed URLs, name the same IPv6 zone, or
 * neither names one: a link-local address is another host on another
 * link, and CURLUPART_HOST leaves the zone out. Its case counts, as an
 * interface's name's does. */
static bool same_zone (CURLU *a, CURLU *b) {
  char *x = NULL;
  char *y = NULL;
  CURLUcode ours = curl_url_get(a, CURLUPART_ZONEID, &x, 0);
  CURLUcode theirs = curl_url_get(b, CURLUPART_ZONEID, &y, 0);
  bool same = (ours == CURLUE_NO_ZONEID && theirs == CURLUE_NO_ZONEID) ||
              (ours == CURLUE_OK && theirs == CURLUE_OK && strcmp(x, y) == 0);
  curl_free(x);
  curl_free(y);
  return same;
}

/* Whether a redirect from `from` to `location` (absolute, or relative to
 * `from`) changes the scheme, host, its IPv6 zone or port. One that cannot be parsed,
 * or whose parse runs out of memory, counts as a change. */
static bool leaves_origin (const char *from, const char *location) {
  CURLU *here = curl_url();
  CURLU *there = curl_url();
  bool leaves = true;
  if (here != NULL && there != NULL &&
      curl_url_set(here, CURLUPART_URL, from, 0) == CURLUE_OK &&
      curl_url_set(there, CURLUPART_URL, from, 0) == CURLUE_OK &&
      curl_url_set(there, CURLUPART_URL, location, CURLU_URLENCODE | CURLU_ALLOW_SPACE) ==
          CURLUE_OK) {
    leaves = !same_part(here, there, CURLUPART_SCHEME) ||
             !same_part(here, there, CURLUPART_HOST) ||
             !same_zone(here, there) ||
             !same_part(here, there, CURLUPART_PORT);
  }
  curl_url_cleanup(here);
  curl_url_cleanup(there);
  return leaves;
}

/* Whether the response names a Location to follow: one that is not
 * empty, which curl passes over. */
static bool redirects (CURL *easy) {
  struct curl_header *location = NULL;
  for (size_t i = 0; curl_easy_header(easy, "Location", i, CURLH_HEADER, -1,
                                      &location) == CURLHE_OK; i++) {
    if (location->value[0] != '\0') return true;
  }
  return false;
}

/* Whether any Location of the response leaves the origin of `from`. Not
 * the one curl follows alone: which that is, curl's own reading of the
 * lines decides, and it differs from its header API's (a first line led
 * by a blank is a header to the API alone). */
static bool any_leaves (CURL *easy, const char *from) {
  struct curl_header *location = NULL;
  for (size_t i = 0; curl_easy_header(easy, "Location", i, CURLH_HEADER, -1,
                                      &location) == CURLHE_OK; i++) {
    if (location->value[0] != '\0' && leaves_origin(from, location->value)) return true;
  }
  return false;
}

/* Marks the transfer ready at the blank line ending the final
 * response's header block: not an interim 1xx one, and not a redirect
 * curl is about to follow (a 3xx carrying a Location, with follow on).
 * `open` returns there, so a body that is slow to start, or never
 * comes, is the business of `read`, not of `open`. */
static size_t header_cb (char *ptr, size_t size, size_t nmemb, void *userdata) {
  struct transfer *t = userdata;
  size_t len = size * nmemb;
  int blank = (len == 2 && ptr[0] == '\r' && ptr[1] == '\n') ||
              (len == 1 && ptr[0] == '\n');
  if (t->ready || !blank) {
    return len;
  }
  long status = 0;
  curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
  if (status >= 100 && status < 200) return len;
  if (t->follow && status >= 300 && status < 400) {
    if (redirects(t->easy)) {
      int resends = t->sends_body &&
                    (status == 307 || status == 308 ||
                     (t->keeps_body && (status == 301 || status == 302)));
      if (resends && t->streams_body) {
        /* The body was read once, from the caller's stream, and is gone:
         * returning short stops the transfer. */
        t->refusal = "http: a redirect would send the request's body again, "
                     "which a streamed opts.body cannot be";
        return 0;
      }
      if (resends || t->pinned || (t->dropping && !t->stripped)) {
        const char *from = NULL;
        curl_easy_getinfo(t->easy, CURLINFO_EFFECTIVE_URL, &from);
        int leaves = from == NULL || any_leaves(t->easy, from);
        if (leaves && resends) {
          /* The body is the caller's for the origin it named: a token
           * form, a client secret. Returning short stops the transfer. */
          t->refusal = "http: a redirect to another origin would send the request's body there";
          return 0;
        }
        if (leaves && t->pinned) {
          /* curl holds only the first origin to the pin. */
          t->refusal = "http: a redirect to another origin, whose key opts.pin does not pin";
          return 0;
        }
        if (leaves && t->dropping && !t->stripped) {
          /* curl reads the list as it builds each request, so the next
           * hop goes with the shorter one; curl's own check drops only
           * Authorization and Cookie, and sends them again on a hop
           * back to the first origin. */
          t->stripped = 1;
          (void)curl_easy_setopt(t->easy, CURLOPT_HTTPHEADER, t->redirect_headers);
        }
      }
      /* A 303, or a 301 or 302 after a method curl does not send as a
       * custom one, turns the request into a GET with no body, and every
       * hop after it goes without one. */
      if (status == 303 || ((status == 301 || status == 302) && !t->keeps_body)) {
        t->sends_body = 0;
      }
      return len;
    }
  }
  t->headed = 1;
  t->ready = 1;
  return len;
}

/* ---- the pump: one wait-and-perform step ------------------------- */

static CURLMcode pump_step (const char **which);

/* Waits (at most a second) for any transfer on the shared multi handle
 * to have something to do, then does it. Since every transfer shares
 * the handle, driving one drives them all; whichever finishes is marked
 * done through its CURLINFO_PRIVATE pointer. Returns CURLM_OK, or the
 * multi handle's own failure, which no amount of waiting would mend,
 * with the call that failed in `*which`. */
static CURLMcode pump_once (const char **which) {
  struct curl_waitfd extra[16];
  unsigned extra_count = 0;
  for (struct script *s = live_scripts; s != NULL; s = s->next) {
    for (size_t i = 0; i < s->opened && extra_count < 16; i++) {
      struct scripted *c = &s->conns[i];
      if (c->fd < 0) continue;
      extra[extra_count].fd = c->fd;
      extra[extra_count].events =
          CURL_WAIT_POLLIN |
          (c->whole && c->written < c->reply_len ? CURL_WAIT_POLLOUT : 0);
      extra[extra_count].revents = 0;
      extra_count++;
    }
  }
  int numfds = 0;
  CURLMcode mc = COSMIC_FAULT("curl_multi_poll")
                      ? CURLM_UNRECOVERABLE_POLL
                      : curl_multi_poll(shared_multi, extra, extra_count, 1000,
                                        &numfds);
  if (mc != CURLM_OK) {
    *which = "curl_multi_poll";
    return mc;
  }
  return pump_step(which);
}

/* Undoes the write callback's pause. Clearing the flag first matters:
 * curl may call the callback, which may pause again, from inside
 * curl_easy_pause. */
static void resume (struct transfer *t) {
  if (!t->paused || t->easy == NULL) return;
  t->paused = 0;
  curl_easy_pause(t->easy, t->upload_paused ? CURLPAUSE_SEND : CURLPAUSE_CONT);
}

/* Undoes the read callback's pause, as [`resume`] undoes the write
 * callback's, keeping that one. */
static void resume_upload (struct transfer *t) {
  if (!t->upload_paused || t->easy == NULL) return;
  t->upload_paused = 0;
  curl_easy_pause(t->easy, t->paused ? CURLPAUSE_RECV : CURLPAUSE_CONT);
}

/* Resumes each streamed body's paused send whose socket has bytes, or
 * its end, to read. */
static void resume_uploads (void) {
  for (struct transfer *t = live_uploads; t != NULL; t = t->upload_next) {
    if (!t->upload_paused) continue;
    struct pollfd p = {.fd = t->upload_fd, .events = POLLIN, .revents = 0};
    if (t->upload_fd < 0 || poll(&p, 1, 0) != 0) resume_upload(t);
  }
}

/* Closes a streamed body's end of its socketpair, so a caller still
 * writing the body is told the transfer takes no more. */
static void upload_close (struct transfer *t) {
  if (t->upload_fd >= 0) {
    close(t->upload_fd);
    t->upload_fd = -1;
  }
}

/* One step of the shared multi handle with no wait: the scripted
 * connections' turn, then curl's, each finished transfer marked done
 * through its CURLINFO_PRIVATE pointer. */
static CURLMcode pump_step (const char **which) {
  CURLMcode mc;
  for (struct script *s = live_scripts; s != NULL; s = s->next) {
    script_step(s);
  }
  resume_uploads();

  int running = 0;
  mc = COSMIC_FAULT("curl_multi_perform")
           ? CURLM_OUT_OF_MEMORY
           : curl_multi_perform(shared_multi, &running);
  if (mc != CURLM_OK) {
    *which = "curl_multi_perform";
    return mc;
  }
  int msgs_left = 0;
  CURLMsg *msg;
  while ((msg = curl_multi_info_read(shared_multi, &msgs_left)) != NULL) {
    if (msg->msg != CURLMSG_DONE) continue;
    struct transfer *finished = NULL;
    curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, &finished);
    if (finished != NULL) {
      finished->done = 1;
      finished->ready = 1;
      finished->result = msg->data.result;
      upload_close(finished);
    }
  }
  return CURLM_OK;
}


/* curl's own message, without the newline it sometimes ends with. A
 * transport failure's errno words in it ("Recv failure: %s") are
 * core/errnos.c's, the same on every OS (patch/curl/). */
static const char *transfer_error (struct transfer *t) {
  if (t->refusal != NULL) return t->refusal;
  if (t->errbuf[0] == '\0') return curl_easy_strerror(t->result);
  size_t end = strlen(t->errbuf);
  while (end > 0 && isspace((unsigned char)t->errbuf[end - 1])) {
    t->errbuf[--end] = '\0';
  }
  return t->errbuf;
}

/* The transfer whose handshake `easy` is, or NULL. */
static struct transfer *transfer_of (CURL *easy) {
  struct transfer *t = NULL;
  if (curl_easy_getinfo(easy, CURLINFO_PRIVATE, (char **)&t) != CURLE_OK) return NULL;
  return t;
}

/* Whether the server's certificate, current in `ctx`, names the host
 * `ssl` asked for by SNI; when it does not, `ctx`'s error says so. Only
 * the subject alternative names count, as in core/tls.c: a certificate
 * that names its host only in the subject's common name is refused,
 * where curl's own check once the handshake is over (ossl_verifyhost)
 * would take it. A host curl sends no SNI for, an IP address, is left to
 * curl. */
static bool names_server (SSL *ssl, X509_STORE_CTX *ctx) {
  const char *host = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
  if (host == NULL || host[0] == '\0') return true;
  X509 *crt = X509_STORE_CTX_get_current_cert(ctx);
  if (crt != NULL && X509_check_host(crt, host, strlen(host),
                                     X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS |
                                         X509_CHECK_FLAG_NEVER_CHECK_SUBJECT,
                                     NULL) == 1) {
    return true;
  }
  X509_STORE_CTX_set_error(ctx, X509_V_ERR_HOSTNAME_MISMATCH);
  return false;
}

/* The verify callback of every TLS connection curl makes
 * ([`use_policy`]), called for each certificate of the chain from
 * the anchor down to the server's own: what AWS-LC found wrong stands,
 * and what Mozilla's root store and OneCRL refuse is refused too
 * (core/trust.c's `cosmic_roots_distrust`), recorded on the transfer for
 * its message, as is a server's certificate for another host
 * ([`names_server`]).
 * A handshake no transfer holds still refuses, into a note no one reads. */
static int verify_peer (int ok, X509_STORE_CTX *ctx) {
  if (!ok) return 0;
  SSL *ssl = X509_STORE_CTX_get_ex_data(ctx, SSL_get_ex_data_X509_STORE_CTX_idx());
  if (ssl == NULL) {
    X509_STORE_CTX_set_error(ctx, X509_V_ERR_UNSPECIFIED);
    return 0;
  }
  CURL *easy = SSL_CTX_get_app_data(SSL_get_SSL_CTX(ssl));
  struct transfer *t = easy != NULL ? transfer_of(easy) : NULL;
  struct cosmic_distrust_note scratch = {{0}, {0}};
  if (cosmic_roots_distrust(ctx, t != NULL ? &t->note : &scratch)) return 0;
  if (X509_STORE_CTX_get_error_depth(ctx) == 0 && !names_server(ssl, ctx)) return 0;
  return 1;
}

/* Whether `code`, an X509_V_ERR_ code, says the chain leads to no root
 * the store holds: no issuer was found for some certificate of it, or it
 * ends at a self-signed one the store does not hold. */
static bool untrusted (long code) {
  return code == X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT ||
    code == X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT ||
    code == X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN ||
    code == X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY ||
    code == X509_V_ERR_UNABLE_TO_VERIFY_LEAF_SIGNATURE;
}

/* Pushes `t`'s failure: curl's message, and for a peer whose chain
 * leads to no root this binary carries, how to get newer ones. Only
 * that is the roots' doing -- a name that does not match, or an expired
 * certificate, is the peer's. The verify result of the origin's
 * handshake, or of the proxy's, says which it was. */
static void push_transfer_error (lua_State *L, struct transfer *t) {
  const char *message = transfer_error(t);
  /* A handshake the server ended or reset with no alert, as some
   * servers answer a ClientHello they cannot take: AWS-LC queues no
   * error, and curl words the empty queue as error 0 of no library. */
  bool unalerted = t->result == CURLE_SSL_CONNECT_ERROR &&
                   strstr(message, "error:00000000:") != NULL;
  if (unalerted) {
    message = "TLS connect error: the server (or proxy) ended or reset the "
              "connection during the handshake, with no alert";
  }
  bool verify = t->result == CURLE_PEER_FAILED_VERIFICATION;
  long code = X509_V_OK;
  long proxy_code = X509_V_OK;
  if (verify) {
    (void)curl_easy_getinfo(t->easy, CURLINFO_SSL_VERIFYRESULT, &code);
    (void)curl_easy_getinfo(t->easy, CURLINFO_PROXY_SSL_VERIFYRESULT, &proxy_code);
  }
  if (verify && t->note.revoked[0] != '\0') {
    lua_pushfstring(L, "%s; the certificate %s is revoked by Mozilla's OneCRL", message,
                    t->note.revoked);
  } else if (verify && t->note.distrusted[0] != '\0') {
    lua_pushfstring(L, "%s; %s", message, t->note.distrusted);
  } else if (verify && (untrusted(code) || untrusted(proxy_code))) {
    lua_pushfstring(L, "%s; %s", message, t->chosen ? CHOSEN_ROOTS : STALE_ROOTS);
  } else if (t->result == CURLE_SSL_CONNECT_ERROR && !t->classical &&
             (unalerted || cosmic_tls_refused_classical(message))) {
    lua_pushfstring(L, "%s; %s", message, COSMIC_TLS_CLASSICAL_HINT);
  } else {
    lua_pushstring(L, message);
  }
}

/* A short name for curl's `result`, for a caller that branches on the
 * kind of failure rather than reading its message: the kinds callers
 * need, and "failed" for every other. */
static const char *transfer_code (CURLcode result) {
  if (result == CURLE_COULDNT_CONNECT) return "couldnt_connect";
  if (result == CURLE_OPERATION_TIMEDOUT) return "timed_out";
  return "failed";
}

/* ---- teardown ------------------------------------------------------ */

#ifdef COSMIC_CHECKED
lua_Integer cosmic_http_live_transfers;
#endif

/* Releases everything `t` holds, once; `open` counts a transfer live
 * from the moment its userdata is made, so each is counted out here. */
static void transfer_release (struct transfer *t) {
#ifdef COSMIC_CHECKED
  if (!t->closed) cosmic_http_live_transfers--;
#endif
  if (t->easy != NULL) {
    curl_multi_remove_handle(shared_multi, t->easy);
    curl_easy_cleanup(t->easy);
    t->easy = NULL;
  }
  curl_slist_free_all(t->request_headers);
  t->request_headers = NULL;
  curl_slist_free_all(t->redirect_headers);
  t->redirect_headers = NULL;
  curl_slist_free_all(t->connect_to);
  t->connect_to = NULL;
  if (t->script != NULL) {
    script_free(t->script);
    t->script = NULL;
  }
  for (size_t i = 0; i < t->dial_count; i++) {
    if (t->dials[i].fd >= 0) close(t->dials[i].fd);
    cosmic_free(t->dials[i].host);
  }
  t->dial_count = 0;
  upload_close(t);
  if (t->upload_peer >= 0) {
    close(t->upload_peer);
    t->upload_peer = -1;
  }
  if (t->upload_prev_next != NULL) {
    *t->upload_prev_next = t->upload_next;
    if (t->upload_next != NULL) t->upload_next->upload_prev_next = t->upload_prev_next;
    t->upload_prev_next = NULL;
  }
  cosmic_free(t->body);
  t->body = NULL;
  t->body_cap = 0;
  t->body_len = 0;
  t->closed = 1;
}

/* ---- Lua-facing functions ------------------------------------------ */

static struct transfer *checked (lua_State *L) {
  struct transfer *t = luaL_checkudata(L, 1, HANDLE_TYPE);
  if (t->closed) {
    luaL_error(L, "http: the response is closed"); /* throws: use after close is
                                                a bug, as in core/sqlite.c */
  }
  return t;
}

static int handle_status (lua_State *L) {
  struct transfer *t = checked(L);
  long status = 0;
  curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
  lua_pushinteger(L, status);
  return 1;
}

static int handle_url (lua_State *L) {
  struct transfer *t = checked(L);
  const char *url = NULL;
  curl_easy_getinfo(t->easy, CURLINFO_EFFECTIVE_URL, &url);
  lua_pushstring(L, url != NULL ? url : "");
  return 1;
}

/* The final response's headers, by lowercased name. A name the response
 * repeats gets its values joined with ", ", as RFC 9110 5.3 allows --
 * except Set-Cookie, whose values may themselves hold commas, which are
 * joined with "\n" instead, a byte no header value can contain. */
static int handle_headers (lua_State *L) {
  struct transfer *t = checked(L);
  lua_newtable(L);
  struct curl_header *h = NULL;
  while ((h = curl_easy_nextheader(t->easy, CURLH_HEADER, -1, h)) != NULL) {
    luaL_Buffer name;
    luaL_buffinit(L, &name);
    for (const char *p = h->name; *p != '\0'; p++) {
      luaL_addchar(&name, (char)tolower((unsigned char)*p));
    }
    luaL_pushresult(&name);
    lua_pushvalue(L, -1);
    if (lua_rawget(L, -3) == LUA_TNIL) {
      lua_pop(L, 1);
      lua_pushstring(L, h->value);
    } else {
      lua_pushstring(L, strcmp(lua_tostring(L, -2), "set-cookie") == 0
                            ? "\n" : ", ");
      lua_pushstring(L, h->value);
      lua_concat(L, 3);
    }
    lua_rawset(L, -3);
  }
  return 1;
}

static int failed (lua_State *L, const char *why) {
  lua_pushnil(L);
  lua_pushstring(L, why);
  return 2;
}

/* The multi handle's refusal, naming the call, pushed as a message;
 * MULTI_FAILED returns it as `nil, err`. Macros rather than functions:
 * nothing a test does on a release core makes a multi call fail, and
 * every function of a core is one a test must enter
 * (internal/build/c_functions.tl). */
#define MULTI_MESSAGE(L, which, mc) \
  lua_pushfstring((L), "%s: %s", (which), curl_multi_strerror(mc))
#define MULTI_FAILED(L, which, mc) failed((L), MULTI_MESSAGE(L, which, mc))

static int handle_read (lua_State *L) {
  struct transfer *t = checked(L);
  lua_Integer max_bytes = luaL_optinteger(L, 2, 65536);
  if (max_bytes <= 0) luaL_error(L, "http: read's max_bytes must be positive");
  /* Outside a task, a caught signal nothing has read ends every read,
   * data at hand or not, so a guard alone ends a body that keeps coming
   * faster than it is read. */
  if (t->blocking && cosmic_signal_caught()) return failed(L, "interrupted");

  if (t->body_len == 0) {
    resume(t);
    while (t->body_len == 0 && !t->done) {
      if (cosmic_signal_caught()) return failed(L, "interrupted");
      const char *which = NULL;
      CURLMcode mc = pump_once(&which);
      if (mc != CURLM_OK) return MULTI_FAILED(L, which, mc);
    }
    if (t->body_len == 0) {
      lua_pushnil(L);
      if (t->result != CURLE_OK) {
        push_transfer_error(L, t);
        lua_pushstring(L, transfer_code(t->result));
        return 3;
      }
      lua_pushliteral(L, ""); /* clean end of body */
      return 2;
    }
  }

  size_t n = (size_t)max_bytes < t->body_len ? (size_t)max_bytes : t->body_len;
  lua_pushlstring(L, t->body, n);
  memmove(t->body, t->body + n, t->body_len - n);
  t->body_len -= n;
  if (t->body_len < BODY_PAUSE_THRESHOLD) resume(t);
  return cosmic_succeeded(L);
}

/* What curl has written to a scripted transfer's connections so far,
 * all of them in order; "" for a transfer over the network. */
static int handle_sent (lua_State *L) {
  struct transfer *t = checked(L);
  if (t->script == NULL) {
    lua_pushliteral(L, "");
    return 1;
  }
  script_step(t->script);
  if (t->script->sent_lost) {
    luaL_error(L, "http: no memory to record what curl sent");
  }
  lua_pushlstring(L, t->script->sent != NULL ? t->script->sent : "",
                  t->script->sent_len);
  return 1;
}

/* How many of a scripted transfer's canned replies curl has taken, one
 * per connection it opened (a followed redirect opens one more); 0 for a
 * transfer over the network. */
static int handle_connections (lua_State *L) {
  struct transfer *t = checked(L);
  lua_pushinteger(L, t->script != NULL ? (lua_Integer)t->script->opened : 0);
  return 1;
}

/* The connections a `dial` transfer opened since the last call: a list
 * of {socket, host, port, id}, id curl's for the connection, each socket the far end of the socketpair
 * curl holds the other end of, now the caller's to carry; an empty list
 * for any other transfer, and for a closed one. */
static int handle_dials (lua_State *L) {
  /* Not `checked`: a closed handle has none, and cosmic.http asks every
   * handle it carries for after each pump, closed or not. */
  struct transfer *t = luaL_checkudata(L, 1, HANDLE_TYPE);
  lua_createtable(L, (int)t->dial_count, 0);
  lua_Integer n = 0;
  for (size_t i = 0; i < t->dial_count; i++) {
    struct dialed *d = &t->dials[i];
    if (d->fd < 0) continue;
    lua_createtable(L, 0, 3);
    lua_pushstring(L, d->host);
    lua_setfield(L, -2, "host");
    lua_pushinteger(L, d->port);
    lua_setfield(L, -2, "port");
    lua_pushinteger(L, (lua_Integer)d->id);
    lua_setfield(L, -2, "id");
    /* The socket owns the descriptor once pushed; a raise before leaves
     * it the transfer's to close. */
    cosmic_socket_push(L, d->fd);
    d->fd = -1;
    lua_setfield(L, -2, "socket");
    lua_rawseti(L, -2, ++n);
  }
  for (size_t i = 0; i < t->dial_count; i++) cosmic_free(t->dials[i].host);
  t->dial_count = 0;
  return 1;
}

/* curl's id for the connection the transfer uses now, or used last
 * (-1 before it has one), and whether the transfer goes on: once it is
 * over, curl may give that connection to another transfer. */
static int handle_connection_id (lua_State *L) {
  struct transfer *t = checked(L);
  curl_off_t id = -1;
  if (curl_easy_getinfo(t->easy, CURLINFO_CONN_ID, &id) != CURLE_OK) id = -1;
  lua_pushinteger(L, (lua_Integer)id);
  lua_pushboolean(L, !t->done);
  return 2;
}

/* dials_closed(): the ids of the `dial` connections curl closed since
 * the last call, in the order it closed them. */
static int http_dials_closed (lua_State *L) {
  lua_createtable(L, (int)closed_dial_count, 0);
  for (size_t i = 0; i < closed_dial_count; i++) {
    lua_pushinteger(L, (lua_Integer)closed_dials[i]);
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  closed_dial_count = 0;
  return 1;
}

/* `close`, and both __gc and __close: a handle closed any way, even one
 * a finalizer elsewhere revives, is `closed`, and its methods raise. */
static int handle_close (lua_State *L) {
  struct transfer *t = luaL_checkudata(L, 1, HANDLE_TYPE);
  transfer_release(t);
  return 0;
}

/* One `open`'s settings, read and checked before anything is made. */
struct request {
  const char *url;
  const char *method; /* NULL: GET, or POST when there is a body */
  const char *body;   /* NULL: none */
  size_t body_len;
  int streamed;           /* the body is read from `upload_fd` */
  curl_off_t body_length; /* a streamed body's length; -1: unknown, sent chunked */
  int follow;
  const char *unix_socket; /* NULL: the network */
  const char *ca_blob; /* NULL: the trust store; else the PEM to trust */
  size_t ca_blob_len;
  const char *pin; /* NULL: none; else CURLOPT_PINNEDPUBLICKEY's value */
  const char *cert_blob; /* NULL: no identity; else its PEM chain */
  size_t cert_blob_len;
  const char *key_blob; /* its PEM private key, with `cert_blob` */
  size_t key_blob_len;
  int classical; /* takes a classical key exchange ([`cosmic_tls_policy`]) */
  const char *redirect_protocols; /* a static CURLOPT_REDIR_PROTOCOLS_STR */
  long max_redirects;
  long connect_timeout_ms;
  long timeout_ms;
  long low_speed_bytes;
  long low_speed_seconds;
};

/* Sets one option on `easy`, or returns curl's refusal from the
 * enclosing function with the option's name in `*which`. */
#define SET(option, value)                                           \
  do {                                                               \
    CURLcode set_rc_ = COSMIC_FAULT("curl_easy_setopt(" #option ")") \
                           ? CURLE_OUT_OF_MEMORY                     \
                           : curl_easy_setopt(easy, option, value);  \
    if (set_rc_ != CURLE_OK) {                                       \
      *which = #option;                                              \
      return set_rc_;                                                \
    }                                                                \
  } while (0)

/* Sets the request's method and body. HEAD, POST and a GET without a
 * body use curl's own options for them, so a redirect curl follows
 * changes the method exactly as RFC 9110 says (a 303, or a 301/302
 * after POST, becomes a GET); any other method, a GET with a body too, is sent as a custom one, still with the body,
 * and keeps it through a 301 or 302: curl sends that body as a POST's,
 * and would otherwise turn the method into a GET there as it does a
 * POST's. */
static CURLcode set_method (struct transfer *t, const struct request *r,
                            const char **which) {
  CURL *easy = t->easy;
  const char *method = r->method;
  if (method != NULL && strcmp(method, "HEAD") == 0) {
    SET(CURLOPT_NOBODY, 1L);
    return CURLE_OK;
  }
  if (r->streamed) {
    t->sends_body = r->body_length != 0;
    t->streams_body = 1;
    SET(CURLOPT_POST, 1L);
    SET(CURLOPT_READFUNCTION, read_cb);
    SET(CURLOPT_READDATA, (void *)t);
    /* curl sends a request again on a kept connection the server has
     * closed meanwhile, which a body read once cannot be: a new one has
     * no such end. */
    SET(CURLOPT_FRESH_CONNECT, 1L);
    SET(CURLOPT_POSTFIELDSIZE_LARGE, r->body_length);
  } else if (r->body != NULL) {
    t->sends_body = r->body_len > 0;
    SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)r->body_len);
    SET(CURLOPT_POSTFIELDS, r->body);
  } else if (method != NULL && strcmp(method, "POST") == 0) {
    SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)0);
    SET(CURLOPT_POSTFIELDS, "");
  }
  /* CURLOPT_POSTFIELDS makes a request a POST: a GET with a body is
   * named, as any other method is, so it goes as the GET it is. */
  if (method != NULL && strcmp(method, "POST") != 0 &&
      (strcmp(method, "GET") != 0 || r->body != NULL || r->streamed)) {
    SET(CURLOPT_CUSTOMREQUEST, method);
    SET(CURLOPT_POSTREDIR, (long)(CURL_REDIR_POST_301 | CURL_REDIR_POST_302));
    t->keeps_body = 1;
  }
  return CURLE_OK;
}

/* Whether `host`, as a parsed URL holds it (an IPv6 address in
 * brackets), is this machine: 127/8, ::1, IPv4-mapped 127/8, the
 * unspecified 0.0.0.0 and ::, which reach it too, or a name curl
 * resolves to loopback itself without asking DNS: "localhost" and any
 * name under it, with or without a trailing dot. */
static bool loopback_host (const char *host) {
  char inner[64];
  size_t n = strlen(host);
  size_t name = n > 0 && host[n - 1] == '.' ? n - 1 : n;
  if ((name == 9 && strncasecmp(host, "localhost", 9) == 0) ||
      (name > 10 && strncasecmp(host + name - 10, ".localhost", 10) == 0)) {
    return true;
  }
  if (n >= 2 && host[0] == '[' && host[n - 1] == ']' && n - 2 < sizeof inner) {
    memcpy(inner, host + 1, n - 2);
    inner[n - 2] = '\0';
    host = inner;
  }
  unsigned char a[16];
  if (inet_pton(AF_INET, host, a) == 1) {
    return a[0] == 127 || (a[0] == 0 && a[1] == 0 && a[2] == 0 && a[3] == 0);
  }
  if (inet_pton(AF_INET6, host, a) != 1) return false;
  static const unsigned char one[16] = {[15] = 1};
  static const unsigned char any[16] = {0};
  static const unsigned char mapped[12] = {[10] = 0xff, [11] = 0xff};
  return memcmp(a, one, 16) == 0 || memcmp(a, any, 16) == 0 ||
         (memcmp(a, mapped, 12) == 0 && a[12] == 127);
}

/* The host `url` names, for the caller to curl_free; NULL where it
 * cannot be read. A proxy may be given with no scheme. */
static char *host_of (const char *url) {
  CURLU *u = curl_url();
  char *host = NULL;
  if (u != NULL && curl_url_set(u, CURLUPART_URL, url, CURLU_GUESS_SCHEME | CURLU_NON_SUPPORT_SCHEME) ==
      CURLUE_OK && curl_url_get(u, CURLUPART_HOST, &host, 0) != CURLUE_OK) {
    host = NULL;
  }
  curl_url_cleanup(u);
  return host;
}

/* The proxy curl would take from the environment for `scheme`, as
 * curl reads it: http_proxy in lower case only for http, then
 * all_proxy. NULL for none. */
static const char *env_proxy (const char *scheme) {
  const char *got = NULL;
  if (strcasecmp(scheme, "https") == 0) {
    got = getenv("https_proxy");
    if (got == NULL || *got == '\0') got = getenv("HTTPS_PROXY");
  } else {
    got = getenv("http_proxy");
  }
  if (got == NULL || *got == '\0') got = getenv("all_proxy");
  if (got == NULL || *got == '\0') got = getenv("ALL_PROXY");
  return got != NULL && *got != '\0' ? got : NULL;
}

/* Whether a request to `url` must not take the environment's proxy:
 * its host is this machine and the proxy is not, so the request, and
 * a token in its headers, would leave the machine, in the clear for
 * http. A proxy on this machine, such as a sandbox's relay to the
 * host's services, is kept. With redirects followed, the hops after
 * the first go direct too. A URL that cannot be read keeps the proxy,
 * which curl then refuses or uses as it would have; a proxy that cannot
 * be read is skipped. */
static bool skips_proxy (const char *url) {
  CURLU *u = curl_url();
  char *scheme = NULL;
  char *host = NULL;
  bool skips = false;
  /* As curl reads it: a URL with no scheme is http. */
  if (u != NULL &&
      curl_url_set(u, CURLUPART_URL, url, CURLU_GUESS_SCHEME | CURLU_NON_SUPPORT_SCHEME) == CURLUE_OK &&
      curl_url_get(u, CURLUPART_SCHEME, &scheme, 0) == CURLUE_OK &&
      curl_url_get(u, CURLUPART_HOST, &host, 0) == CURLUE_OK && loopback_host(host)) {
    const char *proxy = env_proxy(scheme);
    if (proxy != NULL) {
      char *at = host_of(proxy);
      skips = at == NULL || !loopback_host(at);
      curl_free(at);
    }
  }
  curl_free(scheme);
  curl_free(host);
  curl_url_cleanup(u);
  return skips;
}

/* Every option but the headers and the script. */
static CURLcode configure (struct transfer *t, const struct request *r,
                           const char **which) {
  CURL *easy = t->easy;
  SET(CURLOPT_PRIVATE, (void *)t);
  SET(CURLOPT_URL, r->url);
  SET(CURLOPT_PROTOCOLS_STR, "http,https");
  SET(CURLOPT_REDIR_PROTOCOLS_STR, r->redirect_protocols);
  SET(CURLOPT_NOSIGNAL, 1L);
  /* As every TCP socket of cosmic.net's: a connection whose peer
   * vanished, a long download or a kept one, fails in 10 minutes. */
  SET(CURLOPT_TCP_KEEPALIVE, 1L);
  SET(CURLOPT_TCP_KEEPIDLE, (long)COSMIC_KEEPALIVE_SECONDS);
  SET(CURLOPT_TCP_KEEPINTVL, (long)COSMIC_KEEPALIVE_SECONDS);
  SET(CURLOPT_TCP_KEEPCNT, (long)COSMIC_KEEPALIVE_PROBES);
  SET(CURLOPT_FOLLOWLOCATION, r->follow ? CURLFOLLOW_OBEYCODE : 0L);
  SET(CURLOPT_MAXREDIRS, r->max_redirects);
  SET(CURLOPT_WRITEFUNCTION, write_cb);
  SET(CURLOPT_WRITEDATA, (void *)t);
  SET(CURLOPT_HEADERFUNCTION, header_cb);
  SET(CURLOPT_HEADERDATA, (void *)t);
  /* A proxy's CONNECT reply is not the response: keep it from the
   * header callback, which would otherwise take it for the final one. */
  SET(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1L);
  SET(CURLOPT_ERRORBUFFER, t->errbuf);
  SET(CURLOPT_CONNECTTIMEOUT_MS, r->connect_timeout_ms);
  SET(CURLOPT_TIMEOUT_MS, r->timeout_ms);
  SET(CURLOPT_LOW_SPEED_LIMIT, r->low_speed_bytes);
  SET(CURLOPT_LOW_SPEED_TIME, r->low_speed_seconds);
  /* Servers and CDNs refuse a request with none; a header the caller
   * sets by that name replaces it. */
  SET(CURLOPT_USERAGENT, "cosmic");
  if (skips_proxy(r->url)) SET(CURLOPT_PROXY, "");
  if (r->ca_blob != NULL) {
    /* curl keys connection reuse and TLS session resumption on the
     * blob, so a request trusting other roots never takes over a
     * connection or a session verified against the store; the store a
     * connection verifies against is [`use_chosen_roots`]'s. A proxy's
     * connection is verified against the same roots. The blob is the
     * handle's second uservalue, alive for as long as curl may read it,
     * so curl takes it without a copy of the 40 KB the "minimal" roots
     * make per request. A new connection keeps a copy of its own. */
    struct curl_blob blob = {(void *)r->ca_blob, r->ca_blob_len,
      CURL_BLOB_NOCOPY};
    SET(CURLOPT_CAINFO_BLOB, &blob);
    SET(CURLOPT_PROXY_CAINFO_BLOB, &blob);
    SET(CURLOPT_SSL_CTX_FUNCTION, use_chosen_roots);
  } else {
    SET(CURLOPT_SSL_CTX_FUNCTION, use_roots);
  }
  /* The policy [`use_policy`] sets, given to curl too, which keys
   * connection reuse and TLS session resumption on the groups and the
   * versions: a transfer that takes no classical key exchange never
   * takes over a connection or a session one that does made. */
  long version = r->classical ? CURL_SSLVERSION_TLSv1_2 : CURL_SSLVERSION_TLSv1_3;
  SET(CURLOPT_SSLVERSION, version | CURL_SSLVERSION_MAX_TLSv1_3);
  SET(CURLOPT_PROXY_SSLVERSION, version | CURL_SSLVERSION_MAX_TLSv1_3);
  SET(CURLOPT_SSL_EC_CURVES,
      r->classical ? COSMIC_TLS_GROUPS : COSMIC_TLS_HYBRID_GROUPS);
  /* Only the origin's key: curl keys connection reuse and TLS session
   * resumption on the pin too. */
  if (r->pin != NULL) {
    SET(CURLOPT_PINNEDPUBLICKEY, r->pin);
    t->pinned = 1;
  }
  if (r->cert_blob != NULL) {
    /* The client's identity, presented to the origin alone (a proxy
     * gets none). curl keys connection reuse and TLS session resumption
     * on both blobs, so a request presenting no identity, or another,
     * never takes over a connection or a session this one authenticated.
     * The blobs are the handle's third and fourth uservalues, alive for
     * as long as curl may read them, so curl takes them without a copy;
     * a new connection keeps a copy of its own. */
    struct curl_blob cert = {(void *)r->cert_blob, r->cert_blob_len,
      CURL_BLOB_NOCOPY};
    struct curl_blob key = {(void *)r->key_blob, r->key_blob_len,
      CURL_BLOB_NOCOPY};
    SET(CURLOPT_SSLCERTTYPE, "PEM");
    SET(CURLOPT_SSLCERT_BLOB, &cert);
    SET(CURLOPT_SSLKEYTYPE, "PEM");
    SET(CURLOPT_SSLKEY_BLOB, &key);
  }
  /* curl sends every redirect it follows through the same socket. */
  if (r->unix_socket != NULL) SET(CURLOPT_UNIX_SOCKET_PATH, r->unix_socket);
  return set_method(t, r, which);
}

/* Routes every connection through the script instead of the network. */
static CURLcode configure_script (struct transfer *t, const char **which) {
  CURL *easy = t->easy;
  SET(CURLOPT_OPENSOCKETFUNCTION, script_socket);
  SET(CURLOPT_OPENSOCKETDATA, (void *)t->script);
  SET(CURLOPT_SOCKOPTFUNCTION, script_sockopt);
  SET(CURLOPT_CONNECT_TO, t->connect_to);
  SET(CURLOPT_PROXY, "");
  /* https too: the reply is then the server's side of the handshake,
   * which is how a test sees a certificate verified by [`use_roots`]. */
  SET(CURLOPT_PROTOCOLS_STR, "http,https");
  SET(CURLOPT_FRESH_CONNECT, 1L);
  SET(CURLOPT_FORBID_REUSE, 1L);
  return CURLE_OK;
}

/* Routes every connection through a socketpair whose far end `dials`
 * hands over, for cosmic.http to carry over the caller's connection.
 * curl keeps a connection in its pool for a later transfer with the same
 * `dial` id, which CONNECT_TO's address carries: curl never reuses a
 * connection whose CONNECT_TO differs, so none goes to another dial's
 * network. [`dial_close`] says when curl closes one. */
static CURLcode configure_dial (struct transfer *t, const char **which) {
  CURL *easy = t->easy;
  SET(CURLOPT_OPENSOCKETFUNCTION, dial_socket);
  SET(CURLOPT_OPENSOCKETDATA, (void *)t);
  SET(CURLOPT_SOCKOPTFUNCTION, script_sockopt);
  SET(CURLOPT_CLOSESOCKETFUNCTION, dial_close);
  SET(CURLOPT_CLOSESOCKETDATA, NULL);
  SET(CURLOPT_CONNECT_TO, t->connect_to);
  SET(CURLOPT_PROXY, "");
  return CURLE_OK;
}


#undef SET

/* Releases `t` and returns `nil, err` for an option curl refused. Never
 * inlined, so the test that has curl refuse an option enters this one
 * copy. */
__attribute__((noinline)) static int setopt_failed (lua_State *L, struct transfer *t, const char *which,
                          CURLcode rc) {
  transfer_release(t);
  lua_pushnil(L);
  lua_pushfstring(L, "curl_easy_setopt(%s): %s", which,
                  curl_easy_strerror(rc));
  return 2;
}

/* Raises unless the headers table on the stack top maps strings to
 * strings: the shape check, which comes before any data check. */
static void headers_check (lua_State *L) {
  lua_pushnil(L);
  while (lua_next(L, -2) != 0) {
    if (lua_type(L, -2) != LUA_TSTRING || lua_type(L, -1) != LUA_TSTRING) {
      bad_option(L, "headers", "a table mapping strings to strings");
    }
    lua_pop(L, 1);
  }
}

/* Whether the header `name`, of `len` bytes, goes on past a redirect to
 * another origin: one of the few that describe the request and carry no
 * credential, in any case, or a conditional If-*. Every other name might
 * be a credential (Authorization, Cookie, X-Api-Key, Signature, DPoP and
 * whatever an API invents), so it is dropped. */
static bool crosses_origin (const char *name, size_t len) {
  static const char *const kept[] = {
    "Accept", "Accept-Encoding", "Accept-Language", "Cache-Control",
    "Content-Length", "Content-Type", "Range", "User-Agent",
  };
  if (len > 3 && strncasecmp(name, "If-", 3) == 0) return true;
  for (size_t k = 0; k < sizeof kept / sizeof kept[0]; k++) {
    if (strlen(kept[k]) == len && strncasecmp(name, kept[k], len) == 0) return true;
  }
  return false;
}

/* Whether a blank value for the header `name` (`len` bytes) goes as
 * "Name:": curl, or `decompress`, may add the header itself, and a blank
 * value removes its own or sends none. */
static bool blank_removes (const char *name, size_t len) {
  static const char *const added[] = {
    "Accept", "Accept-Encoding", "Authorization", "Content-Length",
    "Content-Type", "Expect", "Proxy-Authorization", "Proxy-Connection",
    "User-Agent",
  };
  for (size_t k = 0; k < sizeof added / sizeof added[0]; k++) {
    if (strlen(added[k]) == len && strncasecmp(name, added[k], len) == 0)
      return true;
  }
  return false;
}

/* Appends each header in the table on the stack top to the request's
 * list as a "Name: value" line, and each [`crosses_origin`] takes to the
 * list for a redirect that leaves the origin. A blank value goes as
 * "Name:", which curl takes as removing the header, where
 * [`blank_removes`]; otherwise as "Name;", which curl sends empty.
 * Returns NULL, or why not when memory runs out. */
static const char *headers_build (lua_State *L, struct transfer *t) {
  lua_pushnil(L);
  while (lua_next(L, -2) != 0) {
    size_t name_len, value_len;
    const char *name = lua_tolstring(L, -2, &name_len);
    const char *value = lua_tolstring(L, -1, &value_len);
    bool blank = true;
    for (size_t i = 0; i < value_len && blank; i++)
      blank = value[i] == ' ' || value[i] == '\t';
    bool removes = blank && blank_removes(name, name_len);
    char *line = cosmic_malloc(name_len + 2 + value_len + 1);
    struct curl_slist *more = NULL;
    struct curl_slist *kept = NULL;
    bool crosses = crosses_origin(name, name_len);
    const char *why = "no memory for the request headers";
    if (line != NULL) {
      memcpy(line, name, name_len);
      if (blank) {
        line[name_len] = removes ? ':' : ';';
        line[name_len + 1] = '\0';
      } else {
        memcpy(line + name_len, ": ", 2);
        memcpy(line + name_len + 2, value, value_len);
        line[name_len + 2 + value_len] = '\0';
      }
      more = COSMIC_FAULT("curl_slist_append")
                 ? NULL
                 : curl_slist_append(t->request_headers, line);
      if (more != NULL) t->request_headers = more;
      if (more != NULL && crosses) {
        kept = COSMIC_FAULT("curl_slist_append")
                   ? NULL
                   : curl_slist_append(t->redirect_headers, line);
        if (kept != NULL) t->redirect_headers = kept;
      }
      why = "curl_slist_append failed for the request headers";
      cosmic_free(line);
    }
    lua_pop(L, 1);
    if (more == NULL || (crosses && kept == NULL)) {
      lua_pop(L, 1);
      return why;
    }
    if (!crosses) t->dropping = 1;
  }
  return NULL;
}

static int http_open (lua_State *L) {
  struct request r;
  memset(&r, 0, sizeof r);
  size_t url_len;
  r.url = luaL_checklstring(L, 1, &url_len);
  if (lua_isnoneornil(L, 2)) {
    lua_settop(L, 1);
    lua_newtable(L);
  }
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_settop(L, 2);

  /* Every option's shape first: each of these raises. */
  size_t method_len = 0;
  r.method = opt_string(L, "method", &method_len); /* index 3 */
  r.body = opt_string(L, "body", &r.body_len);     /* index 4 */
  int has_headers = opt_table(L, "headers");       /* index 5 */
  if (has_headers) headers_check(L);
  int has_script = opt_table(L, "script");         /* index 6 */
  if (has_script) script_check(L);
  size_t unix_socket_len = 0;
  r.unix_socket = opt_string(L, "unix_socket", &unix_socket_len); /* index 7 */
  r.ca_blob = opt_string(L, "ca_blob", &r.ca_blob_len); /* index 8 */
  size_t pin_len = 0;
  r.pin = opt_string(L, "pin", &pin_len); /* index 9 */
  r.cert_blob = opt_string(L, "cert_blob", &r.cert_blob_len); /* index 10 */
  r.key_blob = opt_string(L, "key_blob", &r.key_blob_len); /* index 11 */
  r.follow = opt_boolean(L, "follow", 1);
  int wait = opt_boolean(L, "wait", 1);
  /* An id per `dial` function, 1 to 2^24 - 1; 0 is none. */
  long dial = opt_integer(L, "dial", 0, 0xFFFFFF);
  r.streamed = opt_boolean(L, "body_stream", 0);
  r.body_length = (curl_off_t)opt_integer(L, "body_length", -1, LONG_MAX);
  r.classical = opt_boolean(L, "classical", 0);
  r.redirect_protocols = opt_redirect_protocols(L, r.url);
  r.max_redirects = opt_integer(L, "max_redirects", 10, MAX_REDIRECTS);
  r.connect_timeout_ms = opt_integer(L, "connect_timeout_ms",
                                     DEFAULT_CONNECT_TIMEOUT_MS, LONG_MAX);
  r.timeout_ms = opt_integer(L, "timeout_ms", 0, LONG_MAX);
  r.low_speed_bytes = opt_integer(L, "low_speed_bytes",
                                  DEFAULT_LOW_SPEED_BYTES, LONG_MAX);
  r.low_speed_seconds = opt_integer(L, "low_speed_seconds",
                                    DEFAULT_LOW_SPEED_SECONDS,
                                    MAX_LOW_SPEED_SECONDS);

  /* Then what they say: a value curl could not send as given is
   * `nil, err`. curl takes C strings, so a NUL anywhere would silently
   * send something shorter. The method and the header lines are checked
   * by cosmic.http, the one caller, with the rule of every header line
   * cosmic writes (Fields.sendable): a token, a value with no control
   * byte. */
  if (memchr(r.url, '\0', url_len) != NULL) {
    return failed(L, "invalid url: contains a NUL byte");
  }
  if (r.unix_socket != NULL) {
    if (unix_socket_len == 0) {
      return failed(L, "invalid unix_socket: empty");
    }
    if (memchr(r.unix_socket, '\0', unix_socket_len) != NULL) {
      return failed(L, "invalid unix_socket: contains a NUL byte");
    }
  }
  if (dial && (r.unix_socket != NULL || has_script)) {
    return failed(L, "invalid dial: not with unix_socket or script");
  }
  if (r.streamed && (r.body != NULL || wait)) {
    return failed(L, "invalid body_stream: not with body, nor with wait");
  }
  if (!r.streamed && r.body_length >= 0) {
    return failed(L, "invalid body_length: only with body_stream");
  }
  if (r.ca_blob != NULL && r.ca_blob_len == 0) {
    return failed(L, "invalid ca_blob: empty");
  }
  if (r.pin != NULL && (pin_len == 0 || memchr(r.pin, '\0', pin_len) != NULL)) {
    return failed(L, "invalid pin: empty or contains a NUL byte");
  }
  if ((r.cert_blob == NULL) != (r.key_blob == NULL)) {
    return failed(L, "invalid identity: needs both cert_blob and key_blob");
  }
  if (r.cert_blob != NULL) {
    /* Read as Tls.client reads one, here rather than at the handshake,
     * where curl's words would name neither; curl is given the chain
     * written again, so the leaf it presents is the one checked. */
    if (!cosmic_tls_identity_chain(L, r.cert_blob, r.cert_blob_len,
                                   r.key_blob, r.key_blob_len)) {
      lua_pushfstring(L, "invalid identity: %s", lua_tostring(L, -1));
      lua_pushnil(L);
      lua_replace(L, -3);
      return 2;
    }
    lua_replace(L, 10);
    r.cert_blob = lua_tolstring(L, 10, &r.cert_blob_len);
  }
  const char *trouble = http_ready(L);
  if (trouble != NULL) return failed(L, trouble);

  /* The four uservalues, the body, the CA blob and the identity's two
   * blobs, keep them alive for as long as curl may still read them,
   * which is well past `open`'s return. */
  struct transfer *t = lua_newuserdatauv(L, sizeof *t, 4); /* index 12 */
  memset(t, 0, sizeof *t);
#ifdef COSMIC_CHECKED
  cosmic_http_live_transfers++;
#endif
  t->upload_fd = -1;
  t->upload_peer = -1;
  luaL_setmetatable(L, HANDLE_TYPE);
  if (r.body != NULL) {
    lua_pushvalue(L, 4);
    lua_setiuservalue(L, 12, 1);
  }
  if (r.ca_blob != NULL) {
    lua_pushvalue(L, 8);
    lua_setiuservalue(L, 12, 2);
  }
  if (r.cert_blob != NULL) {
    lua_pushvalue(L, 10);
    lua_setiuservalue(L, 12, 3);
    lua_pushvalue(L, 11);
    lua_setiuservalue(L, 12, 4);
  }

  t->easy = COSMIC_FAULT("curl_easy_init") ? NULL : curl_easy_init();
  if (t->easy == NULL) {
    transfer_release(t);
    return failed(L, "curl_easy_init failed");
  }
  if (r.streamed) {
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
      int err = errno;
      transfer_release(t);
      return failed(L, lua_pushfstring(L, "cannot make a socketpair for the streamed body: %s",
                                      cosmic_errno_describe(err, NULL)));
    }
    /* The transfer owns both ends from here, so a failure below closes them. */
    t->upload_fd = fds[0];
    t->upload_peer = fds[1];
    /* Nonblocking: a read of `upload_fd` with nothing there would hold
     * the whole process inside curl. */
    for (int i = 0; i < 2; i++) {
      int flags = fcntl(fds[i], F_GETFL);
      if (flags < 0 || fcntl(fds[i], F_SETFL, flags | O_NONBLOCK) != 0 ||
          fcntl(fds[i], F_SETFD, FD_CLOEXEC) != 0) {
        int err = errno;
        transfer_release(t);
        return failed(L, lua_pushfstring(L, "cannot set up the streamed body's socketpair: %s",
                                        cosmic_errno_describe(err, NULL)));
      }
    }
#ifdef SO_NOSIGPIPE
    int on = 1;
    setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    t->upload_next = live_uploads;
    t->upload_prev_next = &live_uploads;
    if (live_uploads != NULL) live_uploads->upload_prev_next = &t->upload_next;
    live_uploads = t;
  }
  t->follow = r.follow;
  t->blocking = wait;
  t->chosen = r.ca_blob != NULL;
  t->ca_blob = r.ca_blob;
  t->ca_blob_len = r.ca_blob_len;
  t->classical = r.classical;
  const char *which = NULL;
  CURLcode rc = configure(t, &r, &which);
  if (rc != CURLE_OK) return setopt_failed(L, t, which, rc);

  if (has_headers) {
    lua_pushvalue(L, 5);
    const char *unbuilt = headers_build(L, t);
    lua_pop(L, 1);
    if (unbuilt != NULL) {
      transfer_release(t);
      return failed(L, unbuilt);
    }
  }
  if (t->request_headers != NULL) {
    rc = COSMIC_FAULT("curl_easy_setopt(CURLOPT_HTTPHEADER)")
             ? CURLE_OUT_OF_MEMORY
             : curl_easy_setopt(t->easy, CURLOPT_HTTPHEADER,
                                t->request_headers);
    if (rc != CURLE_OK) {
      return setopt_failed(L, t, "CURLOPT_HTTPHEADER", rc);
    }
  }

  if (has_script) {
    lua_pushvalue(L, 6);
    t->script = script_new(L);
    lua_pop(L, 1);
    if (t->script == NULL) {
      transfer_release(t);
      return failed(L, "no memory for the script");
    }
    t->connect_to = COSMIC_FAULT("curl_slist_append")
                        ? NULL
                        : curl_slist_append(NULL, "::127.0.0.1:");
    if (t->connect_to == NULL) {
      transfer_release(t);
      return failed(L, "curl_slist_append failed for the script");
    }
    rc = configure_script(t, &which);
    if (rc != CURLE_OK) return setopt_failed(L, t, which, rc);
  }
  if (dial) {
    /* Never connected to: dial_socket makes the socket. */
    char to[32];
    snprintf(to, sizeof to, "::127.%ld.%ld.%ld:0", (dial >> 16) & 0xFF,
             (dial >> 8) & 0xFF, dial & 0xFF);
    t->connect_to = COSMIC_FAULT("curl_slist_append")
                        ? NULL
                        : curl_slist_append(NULL, to);
    if (t->connect_to == NULL) {
      transfer_release(t);
      return failed(L, "curl_slist_append failed for dial");
    }
    rc = configure_dial(t, &which);
    if (rc != CURLE_OK) return setopt_failed(L, t, which, rc);
  }

  CURLMcode mc = COSMIC_FAULT("curl_multi_add_handle")
                    ? CURLM_OUT_OF_MEMORY
                    : curl_multi_add_handle(shared_multi, t->easy);
  if (mc != CURLM_OK) {
    transfer_release(t);
    return MULTI_FAILED(L, "curl_multi_add_handle", mc);
  }
  /* With `wait = false` the caller waits: it pumps (`pump_fds`, `pump`)
   * until `ready`, then asks `settled`. */
  if (!wait) {
    lua_settop(L, 12);
    return cosmic_succeeded(L);
  }
  while (!t->ready) {
    if (cosmic_signal_caught()) {
      transfer_release(t);
      return failed(L, "interrupted");
    }
    mc = pump_once(&which);
    if (mc != CURLM_OK) {
      transfer_release(t);
      return MULTI_FAILED(L, which, mc);
    }
  }
  /* A failure after the headers is the body's, for `read` to report. */
  if (t->done && t->result != CURLE_OK && !t->headed && t->body_len == 0) {
    lua_pushnil(L);
    push_transfer_error(L, t);
    lua_pushstring(L, transfer_code(t->result));
    transfer_release(t);
    return 3;
  }
  lua_settop(L, 12);
  return cosmic_succeeded(L);
}

/* pump_fds(): what the shared multi handle waits on, for a caller that
 * waits itself (a task of Poll.run) rather than in pump_once: a list of
 * descriptors, a list of the poll(2) events each waits for (POLLIN,
 * POLLOUT), and how long curl's own timers let the caller wait, in
 * milliseconds, -1 for no limit. The scripted transport's connections
 * are among the descriptors, as is a streamed body's socket while its
 * send waits for more. The caller then calls `pump`. */
static int http_pump_fds (lua_State *L) {
  lua_newtable(L);
  lua_newtable(L);
  lua_Integer n = 0;
  for (struct script *s = live_scripts; s != NULL; s = s->next) {
    for (size_t i = 0; i < s->opened; i++) {
      struct scripted *c = &s->conns[i];
      if (c->fd < 0) continue;
      n++;
      lua_pushinteger(L, c->fd);
      lua_rawseti(L, -3, n);
      lua_pushinteger(L, POLLIN | (c->whole && c->written < c->reply_len ? POLLOUT : 0));
      lua_rawseti(L, -2, n);
    }
  }
  for (struct transfer *t = live_uploads; t != NULL; t = t->upload_next) {
    if (!t->upload_paused || t->upload_fd < 0) continue;
    n++;
    lua_pushinteger(L, t->upload_fd);
    lua_rawseti(L, -3, n);
    lua_pushinteger(L, POLLIN);
    lua_rawseti(L, -2, n);
  }
  long timeout_ms = -1;
  if (shared_multi != NULL) {
    unsigned need = 0;
    CURLMcode mc = curl_multi_waitfds(shared_multi, NULL, 0, &need);
    if (mc != CURLM_OK) return MULTI_FAILED(L, "curl_multi_waitfds", mc);
    if (need > 0) {
      /* A userdata, so the lua_rawseti below, which can raise, leaks
       * nothing; it sits under the two lists until the return. */
      struct curl_waitfd *fds = lua_newuserdatauv(L, need * sizeof *fds, 0);
      lua_insert(L, -3);
      unsigned got = 0;
      mc = curl_multi_waitfds(shared_multi, fds, need, &got);
      if (mc != CURLM_OK) return MULTI_FAILED(L, "curl_multi_waitfds", mc);
      for (unsigned i = 0; i < got && i < need; i++) {
        short events = 0;
        if (fds[i].events & (CURL_WAIT_POLLIN | CURL_WAIT_POLLPRI)) events |= POLLIN;
        if (fds[i].events & CURL_WAIT_POLLOUT) events |= POLLOUT;
        n++;
        lua_pushinteger(L, fds[i].fd);
        lua_rawseti(L, -3, n);
        lua_pushinteger(L, events);
        lua_rawseti(L, -2, n);
      }
    }
    mc = curl_multi_timeout(shared_multi, &timeout_ms);
    if (mc != CURLM_OK) return MULTI_FAILED(L, "curl_multi_timeout", mc);
  }
  lua_pushinteger(L, timeout_ms);
  return 3;
}

/* adopt(id, fd): puts the connected stream socket `fd` in place of
 * curl's end of the `dial` connection curl's `id` names, under curl's own
 * descriptor number, so that curl reads and writes the socket itself
 * and nothing carries its bytes. The caller first moves on to `fd` what
 * curl wrote to its end, and calls this before curl can write again
 * (before the next pump): what is left in the old pair is lost. `fd`
 * stays the caller's to close; the socket lives on under curl's
 * number. False where curl has closed its end, or `fd` cannot take its
 * place. */
static int http_adopt (lua_State *L) {
  lua_Integer id = luaL_checkinteger(L, 1);
  int fd = cosmic_checkfd(L, 2);
  curl_socket_t curl_fd = CURL_SOCKET_BAD;
  for (size_t i = 0; i < open_dial_count; i++) {
    if (open_dials[i].id == (curl_off_t)id) {
      curl_fd = open_dials[i].fd;
      break;
    }
  }
  if (curl_fd < 0) return cosmic_fail_effect(L, EBADF);
  /* curl waits on its descriptor and never blocks on it; the flag is
   * the open file's, which `fd`'s other holder shares. */
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  /* What curl sets on a socket it opens, which its end of the pair could
   * not take: small writes go at once, and a write to a closed peer
   * fails rather than raising SIGPIPE. */
  int on = 1;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#ifdef SO_NOSIGPIPE
  (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
#if defined(__linux__)
  int moved;
  COSMIC_RETRY(moved, dup3(fd, curl_fd, O_CLOEXEC));
#else
  int moved;
  COSMIC_RETRY(moved, dup2(fd, curl_fd));
  if (moved >= 0 && fcntl(curl_fd, F_SETFD, FD_CLOEXEC) != 0) moved = -1;
#endif
  if (moved < 0) return cosmic_fail_effect(L, errno);
  /* The number names another file now: a run's epoll set that watched
   * the old one watches this one from its next wait. */
  cosmic_fd_closed(curl_fd);
  return cosmic_ok(L);
}

/* pump(): does what the shared multi handle has to do now, without
 * waiting, as pump_once does after its wait: true and "", or nil and
 * the multi handle's failure. */
static int http_pump (lua_State *L) {
  if (shared_multi == NULL) return cosmic_done(L);
  const char *which = NULL;
  CURLMcode mc = pump_step(&which);
  if (mc != CURLM_OK) return MULTI_FAILED(L, which, mc);
  return cosmic_done(L);
}

/* handle:body_socket(): the caller's end of a streamed body's
 * socketpair, once, as an owned socket to write the body into and close
 * at its end; nil for any other transfer, and after the first call. */
static int handle_body_socket (lua_State *L) {
  struct transfer *t = checked(L);
  if (t->upload_peer < 0) {
    lua_pushnil(L);
    return 1;
  }
  /* The socket owns the descriptor once pushed; a raise before leaves
   * it the transfer's to close. */
  cosmic_socket_push(L, t->upload_peer);
  t->upload_peer = -1;
  return 1;
}

/* handle:fail_body(): the caller's streamed body failed, so the end of
 * its socket is no clean end of the body: the transfer fails at it. */
static int handle_fail_body (lua_State *L) {
  struct transfer *t = luaL_checkudata(L, 1, HANDLE_TYPE);
  t->upload_failed = 1;
  return 0;
}

/* handle:ready(): whether the final response's headers are known, or
 * the transfer is over: an `open` with `wait = false` is pumped until
 * it is. */
static int handle_ready (lua_State *L) {
  struct transfer *t = checked(L);
  lua_pushboolean(L, t->ready);
  return 1;
}

/* handle:settled(): once ready, true and "", or, where the transfer
 * failed before any header arrived, nil, why and its code, as `open`
 * returns when it waits itself. */
static int handle_settled (lua_State *L) {
  struct transfer *t = checked(L);
  if (t->done && t->result != CURLE_OK && !t->headed && t->body_len == 0) {
    lua_pushnil(L);
    push_transfer_error(L, t);
    lua_pushstring(L, transfer_code(t->result));
    return 3;
  }
  return cosmic_done(L);
}

/* handle:waiting(): whether `read` would have to pump before it could
 * return, with no body held and the transfer not over. It resumes a
 * paused transfer first, as `read` does, so that pumping can fill the
 * body. */
static int handle_waiting (lua_State *L) {
  struct transfer *t = checked(L);
  if (t->body_len == 0) resume(t);
  lua_pushboolean(L, t->body_len == 0 && !t->done);
  return 1;
}

static const luaL_Reg handle_methods[] = {
  {"status", handle_status}, {"url", handle_url},
  {"headers", handle_headers}, {"read", handle_read},
  {"sent", handle_sent},     {"connections", handle_connections},
  {"close", handle_close},   {"ready", handle_ready},
  {"settled", handle_settled}, {"waiting", handle_waiting},
  {"dials", handle_dials},   {"connection_id", handle_connection_id},
  {"body_socket", handle_body_socket}, {"fail_body", handle_fail_body},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"open", http_open},
  {"roots", cosmic_trust_roots},
  {"public_key", cosmic_trust_public_key},
  {"check_certificate", cosmic_trust_check_certificate},
  {"verify_chain", cosmic_trust_verify_chain},
  {"verify_signature", cosmic_trust_verify_signature},
  {"pump_fds", http_pump_fds},
  {"pump", http_pump},
  {"adopt", http_adopt},
  {"dials_closed", http_dials_closed},
  {NULL, NULL},
};

int cosmic_open_http (lua_State *L) {
  cosmic_metatable(L, HANDLE_TYPE, handle_close, handle_close, handle_methods);

  luaL_newlib(L, module);
  return 1;
}
