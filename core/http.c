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
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <curl/curl.h>

#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include "crypto.h"
#include "fail.h"
#include "fault.h"
#include "guard.h"
#include "memory.h"
#include "process.h"
#include "store.h"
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

/* One scripted connection's far end (-1 until curl opens it, and again
 * once curl closes its own), its canned reply, and how much of that
 * is written. */
struct scripted {
  int fd;
  char *reply;
  size_t reply_len;
  size_t written;
};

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

struct transfer {
  CURL *easy;
  struct curl_slist *request_headers;
  /* `request_headers` but those [`crosses_origin`] refuses, for every
   * hop once a redirect leaves the origin. */
  struct curl_slist *redirect_headers;
  int dropping; /* a request header is one [`crosses_origin`] refuses */
  int stripped;    /* the hops from here on go with `redirect_headers` */
  struct curl_slist *connect_to;
  struct script *script;
  char errbuf[CURL_ERROR_SIZE];

  char *body;
  size_t body_len;
  size_t body_cap;

  int ready;  /* the final response's headers are known, or it is over */
  int headed; /* the final response's header block has ended */
  int follow; /* curl follows a redirect's Location itself */
  /* The request's body goes again on a followed 307 or 308, and on a
   * 301 or 302 too when `keeps_body` (a method curl sends as a custom
   * one, [`set_method`]). */
  int sends_body;
  int keeps_body;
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
  /* Takes a classical key exchange and TLS 1.2 ([`cosmic_tls_policy`]). */
  int classical;
  CURLcode result;
};

/* ---- once per process ------------------------------------------ */

static int curl_ready;
static CURLM *shared_multi;
static struct script *live_scripts;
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

/* The trust store: every CA root the binary's own database carries
 * (`ca_roots`, which build/roots.tl fills from Mozilla's bundle), plus
 * the certificates in $SSL_CERT_FILE when it names a readable file --
 * which is how a TLS-intercepting proxy's own CA gets trusted. Parsed
 * once and kept for the life of the process: [`use_roots`] hands it to
 * every TLS connection, a proxy's included, of a request that chose no
 * roots of its own (`ca_blob`). `root_list` holds the same certificates
 * in the order they were read, for [`http_roots`]: an X509_STORE gives
 * them back in no set order. */
static X509_STORE *roots;
static STACK_OF(X509) *root_list;

static int roots_ready;

/* A carried root Mozilla trusts for no server certificate issued after a
 * date (`ca_roots.distrust_after`, build/roots.tl): the certificate, its
 * label, and that date as `YYYYMMDDHHMMSS` in UTC. */
struct distrusted {
  X509 *cert;
  char label[96];
  char after[15];
};

/* A certificate Mozilla's OneCRL revokes (`ca_revoked`, build/onecrl.tl):
 * by its issuer's DER Name and its serial number's bytes, or, `by_key`,
 * by its subject's DER Name and the SHA-256 of its SubjectPublicKeyInfo,
 * which catches every certificate of that name and key. */
struct revoked {
  bool by_key;
  unsigned char *name;
  size_t name_len;
  unsigned char *value;
  size_t value_len;
};

/* Every certificate OneCRL revokes, read with the trust store and kept
 * with it. */
static struct revoked *revoked;
static size_t revoked_count;

/* Every carried root with a distrust date, read with the rest of the
 * trust store and kept with it. */
static struct distrusted *distrusted;
static size_t distrusted_count;
/* How many certificates at the head of `root_list` are the binary's own
 * roots; the rest came from $SSL_CERT_FILE. */
static int carried_roots;

/* Whether the errors AWS-LC queued since the last ERR_clear_error say an
 * allocation failed. Empties the queue. */
static bool ran_out_of_memory (void) {
  bool out;
  (void)cosmic_aws_drain(&out);
  return out;
}

/* The certificate whose DER is all of `der`, or NULL: a certificate with
 * bytes after it is none, as one in `ca_roots` never has, and nor is one
 * with an extension AWS-LC cannot decode. d2i_X509 leaves extensions
 * undecoded until a verification asks for them;
 * X509_get_extension_flags decodes them now, so that such a certificate
 * is refused when it is read (a malformed basicConstraints, say), not
 * only when a chain holding it is verified. */
static X509 *read_der (const unsigned char *der, size_t len) {
  if (len > LONG_MAX) return NULL;
  const unsigned char *p = der;
  X509 *crt = d2i_X509(NULL, &p, (long)len);
  if (crt != NULL && (p != der + len || (X509_get_extension_flags(crt) & EXFLAG_INVALID) != 0)) {
    X509_free(crt);
    return NULL;
  }
  return crt;
}

/* Trusts `crt`, which the store and `root_list` then hold. False when
 * there was no memory to. */
static bool trust (X509 *crt) {
  if (!X509_STORE_add_cert(roots, crt)) return false;
  if (sk_X509_push(root_list, crt) == 0) return false;
  X509_up_ref(crt);
  return true;
}

/* Trusts each certificate of `text`, `len` bytes of one DER certificate
 * or of PEM. One that does not parse is left out, as is every block not
 * of a CERTIFICATE; PEM that is not even that ends the reading. False
 * only when there was no memory. */
static bool trust_text (const unsigned char *text, size_t len) {
  /* DER is a SEQUENCE, so it starts 0x30: tried first, so that a DER
   * certificate whose bytes hold "-----BEGIN " is read as DER. Text
   * that merely starts with "0" falls through to PEM. */
  if (len > 0 && text[0] == 0x30) {
    ERR_clear_error();
    X509 *crt = read_der(text, len);
    if (crt != NULL) {
      bool ok = trust(crt);
      X509_free(crt);
      return ok;
    }
    if (ran_out_of_memory()) return false;
  }
  if (len > INT_MAX) return true;
  BIO *bio = BIO_new_mem_buf(text, (int)len);
  if (bio == NULL) return false;
  bool ok = true;
  for (;;) {
    char *name = NULL;
    char *header = NULL;
    unsigned char *der = NULL;
    long der_len = 0;
    ERR_clear_error();
    if (!PEM_read_bio(bio, &name, &header, &der, &der_len)) {
      ok = !ran_out_of_memory();
      break;
    }
    if (strcmp(name, "CERTIFICATE") == 0 && der_len > 0) {
      X509 *crt = read_der(der, (size_t)der_len);
      if (crt != NULL) {
        ok = trust(crt);
        X509_free(crt);
      } else {
        ok = !ran_out_of_memory();
      }
    }
    OPENSSL_free(name);
    OPENSSL_free(header);
    OPENSSL_free(der);
    if (!ok) break;
  }
  BIO_free(bio);
  return ok;
}

/* Adds the certificates in $SSL_CERT_FILE, when it names a readable
 * regular file, to `roots`. A certificate there that does not parse is
 * left out, trusted no more than one missing. False only when there was
 * no memory to read the file. The file is opened close-on-exec, so
 * a child started meanwhile inherits no descriptor, and without
 * blocking, so a FIFO named there is skipped rather than waited on; a
 * regular file's reads ignore O_NONBLOCK. Read through open(2), since
 * not every libc's fopen takes "e". */
static bool add_cert_file (void) {
  const char *path = getenv("SSL_CERT_FILE");
  if (path == NULL || path[0] == '\0') return true;
  int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
  if (fd < 0) return true;
  bool ok = true;
  struct stat st;
  /* A directory, whose size says nothing of what it holds, and a device
   * or a FIFO, which has none, hold no certificates. */
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
    size_t size = (size_t)st.st_size;
    unsigned char *text = cosmic_malloc(size);
    if (text == NULL) {
      ok = false;
    } else {
      /* A file that shrank meanwhile is read as far as it goes. */
      size_t got = 0;
      while (got < size) {
        ssize_t n = read(fd, text + got, size - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        got += (size_t)n;
      }
      ok = trust_text(text, got);
      cosmic_free(text);
    }
  }
  close(fd);
  return ok;
}

/* Keeps the root of `stmt`'s row, `crt`, in `distrusted` when the row
 * names a distrust date (column 1, its label column 2). Returns NULL, or
 * why not: there was no memory, or the date is not `YYYYMMDDHHMMSS`. */
static const char *keep_distrusted (sqlite3_stmt *stmt, X509 *crt) {
  const char *after = (const char *)sqlite3_column_text(stmt, 1);
  if (after == NULL || after[0] == '\0') return NULL;
  if (strlen(after) != 14 || strspn(after, "0123456789") != 14) {
    return "no CA roots: a root's distrust date is not YYYYMMDDHHMMSS";
  }
  struct distrusted *grown = cosmic_realloc(distrusted, (distrusted_count + 1) * sizeof *grown);
  if (grown == NULL) return "no memory for the CA roots";
  distrusted = grown;
  struct distrusted *one = &distrusted[distrusted_count];
  X509_up_ref(crt);
  one->cert = crt;
  const char *label = (const char *)sqlite3_column_text(stmt, 2);
  snprintf(one->label, sizeof one->label, "%s", label != NULL ? label : "");
  memcpy(one->after, after, sizeof one->after);
  distrusted_count++;
  return NULL;
}

/* Fills `revoked` from the `ca_revoked` rows of `db`, the binary's own
 * database. Returns NULL, or why not: there is no such table, a row is
 * of a kind this does not know, or there was no memory. */
static const char *load_revoked (sqlite3 *db) {
  sqlite3_stmt *stmt = NULL;
  if (sqlite3_prepare_v2(db, "SELECT kind, name, value FROM main.ca_revoked", -1, &stmt,
                         NULL) != SQLITE_OK) {
    sqlite3_finalize(stmt);
    return "no revoked certificates: the binary's database has no ca_revoked table";
  }
  const char *trouble = NULL;
  int rc = SQLITE_DONE;
  while (trouble == NULL && (rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    const char *kind = (const char *)sqlite3_column_text(stmt, 0);
    const unsigned char *name = sqlite3_column_blob(stmt, 1);
    int name_len = sqlite3_column_bytes(stmt, 1);
    const unsigned char *value = sqlite3_column_blob(stmt, 2);
    int value_len = sqlite3_column_bytes(stmt, 2);
    bool by_key = kind != NULL && strcmp(kind, "key") == 0;
    if (kind == NULL || (!by_key && strcmp(kind, "serial") != 0) || name == NULL ||
        name_len <= 0 || value == NULL || value_len <= 0) {
      trouble = "no revoked certificates: a row of ca_revoked is of no kind this reads";
      break;
    }
    struct revoked *grown = cosmic_realloc(revoked, (revoked_count + 1) * sizeof *grown);
    if (grown == NULL) {
      trouble = "no memory for the revoked certificates";
      break;
    }
    revoked = grown;
    unsigned char *bytes = cosmic_malloc((size_t)name_len + (size_t)value_len);
    if (bytes == NULL) {
      trouble = "no memory for the revoked certificates";
      break;
    }
    memcpy(bytes, name, (size_t)name_len);
    memcpy(bytes + name_len, value, (size_t)value_len);
    revoked[revoked_count] = (struct revoked){by_key, bytes, (size_t)name_len,
      bytes + name_len, (size_t)value_len};
    revoked_count++;
  }
  if (trouble == NULL && rc != SQLITE_DONE) {
    trouble = "no CA roots: reading the binary's database failed";
  }
  sqlite3_finalize(stmt);
  return trouble;
}

/* Fills `roots` from the `ca_roots` rows of the last database the store
 * searches, which is always the binary's own, so a project's database
 * never adds a root, and `distrusted` from those of them with a distrust
 * date. Returns NULL, or why not, leaving `roots` empty.
 * A binary with no roots refuses every request, plain http too, rather
 * than trusting some other set: one whose own database is missing or
 * holds none is broken, and says so at its first request. */
static const char *load_roots (lua_State *L) {
  int count = cosmic_store_count(L);
  sqlite3 *db = count > 0 ? cosmic_store_database(L, count) : NULL;
  if (db == NULL) return "no CA roots: this binary carries no database";
  sqlite3_stmt *stmt = NULL;
  if (sqlite3_prepare_v2(db, "SELECT der, distrust_after, label FROM main.ca_roots",
                         -1, &stmt, NULL) != SQLITE_OK) {
    sqlite3_finalize(stmt);
    return "no CA roots: the binary's database has no ca_roots table";
  }
  roots = X509_STORE_new();
  root_list = sk_X509_new_null();
  const char *trouble = NULL;
  /* As curl's own store would: an anchor need not be self-signed, so an
   * intermediate trusted here ends a chain, and a chain is built through
   * the store's certificates before any the peer sent. */
  if (roots == NULL || root_list == NULL ||
      !X509_STORE_set_flags(roots, X509_V_FLAG_TRUSTED_FIRST | X509_V_FLAG_PARTIAL_CHAIN)) {
    trouble = "no memory for the CA roots";
  }
  int trusted = 0;
  int rc = SQLITE_DONE;
  while (trouble == NULL && (rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    const unsigned char *der = sqlite3_column_blob(stmt, 0);
    int len = sqlite3_column_bytes(stmt, 0);
    if (der == NULL || len <= 0) continue;
    /* TODO: have core/allocation_test.tl refuse these reads' allocations
     * (AWS-LC allocates through the checked heap, but no test walks this
     * path); until then an allocation failure is told from a certificate
     * it cannot read only by the error it queues. */
    ERR_clear_error();
    X509 *crt = read_der(der, (size_t)len);
    if (crt == NULL) {
      if (ran_out_of_memory()) trouble = "no memory for the CA roots";
      continue;
    }
    if (trust(crt)) {
      trusted++;
      trouble = keep_distrusted(stmt, crt);
    } else {
      trouble = "no memory for the CA roots";
    }
    X509_free(crt);
  }
  if (trouble == NULL && rc != SQLITE_DONE) {
    trouble = "no CA roots: reading the binary's database failed";
  }
  sqlite3_finalize(stmt);
  if (trouble == NULL && trusted == 0) {
    trouble = "no CA roots: the binary's database holds none; `cosmic refresh cacert "
      "--binary <this program> -o <copy>` writes a copy that has them";
  }
  carried_roots = trusted;
  if (trouble == NULL) trouble = load_revoked(db);
  if (trouble == NULL && !add_cert_file()) {
    trouble = "no memory for $SSL_CERT_FILE";
  }
  if (trouble != NULL) {
    X509_STORE_free(roots);
    roots = NULL;
    sk_X509_pop_free(root_list, X509_free);
    root_list = NULL;
    for (size_t i = 0; i < distrusted_count; i++) X509_free(distrusted[i].cert);
    cosmic_free(distrusted);
    distrusted = NULL;
    distrusted_count = 0;
    for (size_t i = 0; i < revoked_count; i++) cosmic_free(revoked[i].name);
    cosmic_free(revoked);
    revoked = NULL;
    revoked_count = 0;
    return trouble;
  }
  roots_ready = 1;
  return NULL;
}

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

/* The CURLOPT_SSL_CTX_FUNCTION of a transfer that chose its roots
 * (`ca_blob`, which curl has put in the context's store already): curl's
 * OpenSSL backend calls it with the SSL_CTX of each TLS connection it
 * sets up, the origin's or a proxy's, after its own set up and before
 * the handshake. It sets cosmic's TLS policy ([`cosmic_tls_policy`]),
 * and has the
 * chain the peer sends checked against Mozilla's distrust dates, OneCRL
 * and the name the client asked for too ([`verify_peer`]), which find
 * the transfer through the context's app data.
 *
 * curl itself leaves the mode at SSL_VERIFY_NONE and judges the chain
 * once the handshake is over. SSL_VERIFY_PEER ends the handshake the
 * moment the peer's chain is refused instead, before any key exchange:
 * cosmic never turns verification off, and curl reads the same verify
 * result either way ([`push_transfer_error`]). */
static CURLcode use_chosen_roots (CURL *easy, void *ssl_ctx, void *data) {
  (void)data;
  struct transfer *t = transfer_of(easy);
  if (!cosmic_tls_policy(ssl_ctx, t != NULL && t->classical)) {
    return CURLE_SSL_CIPHER;
  }
  SSL_CTX_set_app_data(ssl_ctx, easy);
  SSL_CTX_set_verify(ssl_ctx, SSL_VERIFY_PEER, verify_peer);
  return CURLE_OK;
}

/* The CURLOPT_SSL_CTX_FUNCTION of every other transfer: as
 * [`use_chosen_roots`], and the store the peer is verified against is
 * the trust store, in place of the empty one curl made. No CRL: curl's
 * own is empty, as cosmic sets no CURLOPT_CRLFILE. */
static CURLcode use_roots (CURL *easy, void *ssl_ctx, void *data) {
  X509_STORE_up_ref(roots);
  SSL_CTX_set_cert_store(ssl_ctx, roots);
  return use_chosen_roots(easy, ssl_ctx, data);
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
  if (!roots_ready) {
    const char *trouble = load_roots(L);
    if (trouble != NULL) return trouble;
  }
  shared_multi = COSMIC_FAULT("curl_multi_init") ? NULL : curl_multi_init();
  if (shared_multi == NULL) return "curl_multi_init failed";
  return NULL;
}

/* ---- request validation ------------------------------------------ */

/* Refuses anything that could smuggle a second header (or a request
 * line) past curl, or send other than what was given: a name or value
 * carrying CR or LF, or a NUL, which would end the C string curl reads
 * early and silently drop the rest; a name containing ':' (which would
 * fold into the value on the wire); or an empty name. Returns NULL if
 * `name`/`value` are fine to send as-is, or a static description of
 * why not. */
static const char *header_problem (const char *name, size_t name_len,
                                   const char *value, size_t value_len) {
  if (name_len == 0) return "a header name is empty";
  for (size_t i = 0; i < name_len; i++) {
    if (name[i] == '\r' || name[i] == '\n') {
      return "a header name must not contain CR or LF";
    }
    if (name[i] == '\0') return "a header name must not contain a NUL byte";
    if (name[i] == ':') return "a header name must not contain ':'";
  }
  for (size_t i = 0; i < value_len; i++) {
    if (value[i] == '\r' || value[i] == '\n') {
      return "a header value must not contain CR or LF";
    }
    if (value[i] == '\0') return "a header value must not contain a NUL byte";
  }
  return NULL;
}

/* True when `method` is an HTTP token (RFC 9110 5.6.2), so it cannot
 * carry a space or line break into the request line -- nor a NUL, which
 * would cut the C string curl reads short. */
static int is_token (const char *method, size_t len) {
  if (len == 0) return 0;
  for (size_t i = 0; i < len; i++) {
    char c = method[i];
    if (c == '\0' || (!isalnum((unsigned char)c) &&
                      strchr("!#$%&'*+-.^_`|~", c) == NULL)) {
      return 0;
    }
  }
  return 1;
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
 * what curl sent, writes as much of the canned reply as fits, and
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
    }
    int curl_closed = got == 0;
    while (!curl_closed && c->written < c->reply_len) {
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

/* Whether a redirect from `from` to `location` (absolute, or relative to
 * `from`) changes the scheme, host or port. One that cannot be parsed,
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
             !same_part(here, there, CURLUPART_PORT);
  }
  curl_url_cleanup(here);
  curl_url_cleanup(there);
  return leaves;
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
    struct curl_header *location = NULL;
    if (curl_easy_header(t->easy, "Location", 0, CURLH_HEADER, -1,
                         &location) == CURLHE_OK &&
        location->value[0] != '\0') {
      int resends = t->sends_body &&
                    (status == 307 || status == 308 ||
                     (t->keeps_body && (status == 301 || status == 302)));
      if (resends || (t->dropping && !t->stripped)) {
        const char *from = NULL;
        curl_easy_getinfo(t->easy, CURLINFO_EFFECTIVE_URL, &from);
        int leaves = from == NULL || leaves_origin(from, location->value);
        if (leaves && resends) {
          /* The body is the caller's for the origin it named: a token
           * form, a client secret. Returning short stops the transfer. */
          t->refusal = "http: a redirect to another origin would send the request's body there";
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
          (c->written < c->reply_len ? CURL_WAIT_POLLOUT : 0);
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
  curl_easy_pause(t->easy, CURLPAUSE_CONT);
}

/* One step of the shared multi handle with no wait: the scripted
 * connections' turn, then curl's, each finished transfer marked done
 * through its CURLINFO_PRIVATE pointer. */
static CURLMcode pump_step (const char **which) {
  CURLMcode mc;
  for (struct script *s = live_scripts; s != NULL; s = s->next) {
    script_step(s);
  }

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
    }
  }
  return CURLM_OK;
}


/* curl's own message, without the newline it sometimes ends with.
 * TODO: a transport failure's message still carries libc's words for
 * its errno -- curl's "Recv failure: %s" and the like format it with
 * strerror_r (vendor/curl/lib/curlx/strerr.c) -- so it differs between
 * Linux and macOS; route curlx_strerror through core/errnos.h with a
 * patch record under patch/curl/ to make it the same on both. */
static const char *transfer_error (struct transfer *t) {
  if (t->refusal != NULL) return t->refusal;
  if (t->errbuf[0] == '\0') return curl_easy_strerror(t->result);
  size_t end = strlen(t->errbuf);
  while (end > 0 && isspace((unsigned char)t->errbuf[end - 1])) {
    t->errbuf[--end] = '\0';
  }
  return t->errbuf;
}

/* The bytes of the DER element at `der`, of `len` bytes, after its tag
 * and length, or NULL when it is not one element. */
static const unsigned char *der_contents (const unsigned char *der, size_t len,
                                          size_t *contents_len) {
  if (len < 2) return NULL;
  size_t at = 2;
  size_t size = der[1];
  if (size & 0x80) {
    size_t octets = size & 0x7f;
    if (octets == 0 || octets > sizeof(size_t) || len < 2 + octets) return NULL;
    size = 0;
    for (size_t i = 0; i < octets; i++) size = (size << 8) | der[2 + i];
    at += octets;
  }
  if (size != len - at) return NULL;
  *contents_len = size;
  return der + at;
}

/* Whether OneCRL revokes `crt`: by its issuer and serial number, or by
 * its subject and the SHA-256 of its SubjectPublicKeyInfo, which is
 * hashed only once a subject matches. A serial or key that cannot be
 * written counts as revoked, so a failure refuses rather than trusts. */
static bool is_revoked (X509 *crt) {
  const uint8_t *issuer = NULL;
  size_t issuer_len = 0;
  const uint8_t *subject = NULL;
  size_t subject_len = 0;
  if (!X509_NAME_get0_der(X509_get_issuer_name(crt), &issuer, &issuer_len) ||
      !X509_NAME_get0_der(X509_get_subject_name(crt), &subject, &subject_len)) {
    return true;
  }
  /* The serial as OneCRL and the certificate spell it: the INTEGER's
   * contents, a leading zero byte and all. */
  unsigned char *serial_der = NULL;
  int serial_der_len = i2d_ASN1_INTEGER(X509_get0_serialNumber(crt), &serial_der);
  if (serial_der_len <= 0) return true;
  size_t serial_len = 0;
  const unsigned char *serial = der_contents(serial_der, (size_t)serial_der_len, &serial_len);
  bool revoked_now = serial == NULL;
  unsigned char hash[SHA256_DIGEST_LENGTH];
  bool hashed = false;
  for (size_t i = 0; !revoked_now && i < revoked_count; i++) {
    const struct revoked *one = &revoked[i];
    if (!one->by_key) {
      revoked_now = issuer_len == one->name_len && serial_len == one->value_len &&
        memcmp(issuer, one->name, one->name_len) == 0 &&
        memcmp(serial, one->value, one->value_len) == 0;
    } else if (subject_len == one->name_len && memcmp(subject, one->name, one->name_len) == 0) {
      if (!hashed) {
        unsigned char *key = NULL;
        int key_len = i2d_X509_PUBKEY(X509_get_X509_PUBKEY(crt), &key);
        if (key_len <= 0) {
          revoked_now = true;
          break;
        }
        SHA256(key, (size_t)key_len, hash);
        OPENSSL_free(key);
        hashed = true;
      }
      revoked_now = one->value_len == sizeof hash && memcmp(hash, one->value, sizeof hash) == 0;
    }
  }
  OPENSSL_free(serial_der);
  return revoked_now;
}

/* The carried root with a distrust date that `crt` is, or NULL. */
static const struct distrusted *distrusted_of (X509 *crt) {
  for (size_t i = 0; i < distrusted_count; i++) {
    if (X509_cmp(crt, distrusted[i].cert) == 0) return &distrusted[i];
  }
  return NULL;
}

/* What Mozilla's root store and OneCRL say of `crt`, at `depth` of a
 * chain a handshake verifies whose trust anchor, when it is one of
 * `distrusted`, is `top`: 0 when they refuse it not, else the
 * X509_V_ERR_ code to refuse it with, recording in `note` what refused
 * it:
 * - X509_V_ERR_CERT_REVOKED for any certificate of the chain OneCRL
 *   revokes ([`is_revoked`]);
 * - X509_V_ERR_CERT_REJECTED for the server's certificate (depth 0)
 *   when `top` trusts no server certificate issued after a date and this
 *   one's notBefore is past it. A root the server presents as its own
 *   certificate is its own `top`, and held to its own date (AWS-LC
 *   refuses a root as no server's certificate first, by its key usage). */
static int distrust_verdict (X509 *crt, int depth, const struct distrusted *top,
                             struct cosmic_distrust_note *note) {
  if (revoked_count > 0 && is_revoked(crt)) {
    if (note->revoked[0] == '\0') {
      cosmic_tls_dn_words(X509_get_subject_name(crt), note->revoked, sizeof note->revoked);
    }
    return X509_V_ERR_CERT_REVOKED;
  }
  if (depth > 0 || top == NULL) return 0;
  struct tm from;
  bool past = true; /* a notBefore that cannot be read is refused */
  if (ASN1_TIME_to_tm(X509_get0_notBefore(crt), &from)) {
    char issued[64];
    snprintf(issued, sizeof issued, "%04d%02d%02d%02d%02d%02d", from.tm_year + 1900,
             from.tm_mon + 1, from.tm_mday, from.tm_hour, from.tm_min, from.tm_sec);
    past = strcmp(issued, top->after) > 0;
  }
  if (!past) return 0;
  if (note->distrusted[0] == '\0') {
    snprintf(note->distrusted, sizeof note->distrusted,
             "the CA root \"%s\" is trusted for no server certificate issued after %s UTC, "
             "as Mozilla's root store says, and this one was", top->label, top->after);
  }
  return X509_V_ERR_CERT_REJECTED;
}

bool cosmic_roots_distrust (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note) {
  X509 *crt = X509_STORE_CTX_get_current_cert(ctx);
  if (crt == NULL) {
    X509_STORE_CTX_set_error(ctx, X509_V_ERR_UNSPECIFIED);
    return true;
  }
  int depth = X509_STORE_CTX_get_error_depth(ctx);
  const struct distrusted *top = NULL;
  if (depth == 0) {
    STACK_OF(X509) *chain = X509_STORE_CTX_get0_chain(ctx);
    size_t length = chain != NULL ? sk_X509_num(chain) : 0;
    if (length > 0) top = distrusted_of(sk_X509_value(chain, length - 1));
  }
  int error = distrust_verdict(crt, depth, top, note);
  if (error == 0) return false;
  X509_STORE_CTX_set_error(ctx, error);
  return true;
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
 * ([`use_chosen_roots`]), called for each certificate of the chain from
 * the anchor down to the server's own: what AWS-LC found wrong stands,
 * and what Mozilla's root store and OneCRL refuse is refused too
 * ([`cosmic_roots_distrust`]), recorded on the transfer for its message,
 * as is a server's certificate for another host ([`names_server`]).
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
 * (build/c_functions.tl). */
#define MULTI_MESSAGE(L, which, mc) \
  lua_pushfstring((L), "%s: %s", (which), curl_multi_strerror(mc))
#define MULTI_FAILED(L, which, mc) failed((L), MULTI_MESSAGE(L, which, mc))

static int handle_read (lua_State *L) {
  struct transfer *t = checked(L);
  lua_Integer max_bytes = luaL_optinteger(L, 2, 65536);
  if (max_bytes <= 0) luaL_error(L, "http: read's max_bytes must be positive");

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
  int follow;
  int verbose;
  const char *unix_socket; /* NULL: the network */
  const char *ca_blob; /* NULL: the trust store; else the PEM to trust */
  size_t ca_blob_len;
  const char *pin; /* NULL: none; else CURLOPT_PINNEDPUBLICKEY's value */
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

/* Sets the request's method and body. GET, HEAD and POST use curl's
 * own options for them, so a redirect curl follows changes the method
 * exactly as RFC 9110 says (a 303, or a 301/302 after POST, becomes a
 * GET); any other method is sent as a custom one, still with the body,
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
  if (r->body != NULL) {
    t->sends_body = r->body_len > 0;
    SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)r->body_len);
    SET(CURLOPT_POSTFIELDS, r->body);
  } else if (method != NULL && strcmp(method, "POST") == 0) {
    SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)0);
    SET(CURLOPT_POSTFIELDS, "");
  }
  /* TODO: a string `body` with `method = "GET"` goes as a POST, since
   * CURLOPT_POSTFIELDS makes it one and GET is not named: name it too
   * once a caller needs a GET with a body (Http.request refuses one
   * until then). */
  if (method != NULL && strcmp(method, "POST") != 0 &&
      strcmp(method, "GET") != 0) {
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
  SET(CURLOPT_VERBOSE, r->verbose ? 1L : 0L);
  /* Servers and CDNs refuse a request with none; a header the caller
   * sets by that name replaces it. */
  SET(CURLOPT_USERAGENT, "cosmic");
  if (skips_proxy(r->url)) SET(CURLOPT_PROXY, "");
  if (r->ca_blob != NULL) {
    /* curl parses the blob into each connection's own chain, and keys
     * connection reuse and TLS session resumption on it, so a request
     * trusting other roots never takes over a connection or a session
     * verified against the store. A proxy's connection is verified
     * against the same roots. The blob is the handle's second uservalue,
     * alive for as long as curl may read it, so curl takes it without a
     * copy of the 40 KB the "minimal" roots make per request. A new
     * connection keeps a copy of its own. */
    struct curl_blob blob = {(void *)r->ca_blob, r->ca_blob_len,
      CURL_BLOB_NOCOPY};
    SET(CURLOPT_CAINFO_BLOB, &blob);
    SET(CURLOPT_PROXY_CAINFO_BLOB, &blob);
    SET(CURLOPT_SSL_CTX_FUNCTION, use_chosen_roots);
  } else {
    SET(CURLOPT_SSL_CTX_FUNCTION, use_roots);
  }
  /* The policy [`use_chosen_roots`] sets, given to curl too, which keys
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
  if (r->pin != NULL) SET(CURLOPT_PINNEDPUBLICKEY, r->pin);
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

/* Pushes why a header in the table on the stack top cannot be sent and
 * returns 1, or returns 0 when every one can. */
static int headers_problem (lua_State *L) {
  lua_pushnil(L);
  while (lua_next(L, -2) != 0) {
    size_t name_len, value_len;
    const char *name = lua_tolstring(L, -2, &name_len);
    const char *value = lua_tolstring(L, -1, &value_len);
    const char *problem = header_problem(name, name_len, value, value_len);
    lua_pop(L, 1);
    if (problem != NULL) {
      /* the key, NULs and all, goes into the message */
      lua_pushliteral(L, "invalid header ");
      lua_insert(L, -2);
      lua_pushliteral(L, ": ");
      lua_pushstring(L, problem);
      lua_concat(L, 4);
      return 1;
    }
  }
  return 0;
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

/* Appends each header in the table on the stack top to the request's
 * list as a "Name: value" line, and each [`crosses_origin`] takes to the
 * list for a redirect that leaves the origin. Returns NULL, or why not when
 * memory runs out. */
static const char *headers_build (lua_State *L, struct transfer *t) {
  lua_pushnil(L);
  while (lua_next(L, -2) != 0) {
    size_t name_len, value_len;
    const char *name = lua_tolstring(L, -2, &name_len);
    const char *value = lua_tolstring(L, -1, &value_len);
    char *line = cosmic_malloc(name_len + 2 + value_len + 1);
    struct curl_slist *more = NULL;
    struct curl_slist *kept = NULL;
    bool crosses = crosses_origin(name, name_len);
    const char *why = "no memory for the request headers";
    if (line != NULL) {
      memcpy(line, name, name_len);
      memcpy(line + name_len, ": ", 2);
      memcpy(line + name_len + 2, value, value_len);
      line[name_len + 2 + value_len] = '\0';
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
  r.follow = opt_boolean(L, "follow", 1);
  int wait = opt_boolean(L, "wait", 1);
  r.verbose = opt_boolean(L, "verbose", 0);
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
   * send something shorter. */
  if (r.method != NULL && !is_token(r.method, method_len)) {
    return failed(L, "invalid method: must be an HTTP token");
  }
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
  if (r.ca_blob != NULL && r.ca_blob_len == 0) {
    return failed(L, "invalid ca_blob: empty");
  }
  if (r.pin != NULL && (pin_len == 0 || memchr(r.pin, '\0', pin_len) != NULL)) {
    return failed(L, "invalid pin: empty or contains a NUL byte");
  }
  if (has_headers) {
    lua_pushvalue(L, 5);
    if (headers_problem(L)) {
      lua_pushnil(L);
      lua_insert(L, -2);
      return 2;
    }
    lua_pop(L, 1);
  }
  const char *trouble = http_ready(L);
  if (trouble != NULL) return failed(L, trouble);

  /* The two uservalues, the body and the CA blob, keep them alive for
   * as long as curl may still read them, which is well past `open`'s
   * return. */
  struct transfer *t = lua_newuserdatauv(L, sizeof *t, 2); /* index 10 */
  memset(t, 0, sizeof *t);
#ifdef COSMIC_CHECKED
  cosmic_http_live_transfers++;
#endif
  luaL_setmetatable(L, HANDLE_TYPE);
  if (r.body != NULL) {
    lua_pushvalue(L, 4);
    lua_setiuservalue(L, 10, 1);
  }
  if (r.ca_blob != NULL) {
    lua_pushvalue(L, 8);
    lua_setiuservalue(L, 10, 2);
  }

  t->easy = COSMIC_FAULT("curl_easy_init") ? NULL : curl_easy_init();
  if (t->easy == NULL) {
    transfer_release(t);
    return failed(L, "curl_easy_init failed");
  }
  t->follow = r.follow;
  t->chosen = r.ca_blob != NULL;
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
    lua_settop(L, 10);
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
  lua_settop(L, 10);
  return cosmic_succeeded(L);
}

/* pump_fds(): what the shared multi handle waits on, for a caller that
 * waits itself (a task of Poll.run) rather than in pump_once: a list of
 * descriptors, a list of the poll(2) events each waits for (POLLIN,
 * POLLOUT), and how long curl's own timers let the caller wait, in
 * milliseconds, -1 for no limit. The scripted transport's connections
 * are among the descriptors. The caller then calls `pump`. */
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
      lua_pushinteger(L, POLLIN | (c->written < c->reply_len ? POLLOUT : 0));
      lua_rawseti(L, -2, n);
    }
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
  {NULL, NULL},
};

/* check_certificate(der): true, "" when AWS-LC reads `der` as one
 * X.509 certificate, as [`load_roots`] reads each of `ca_roots`; false
 * and why when it does not. What `cosmic refresh` holds a
 * new bundle to, so a root the binary would drop is refused before it
 * is written. Raises when AWS-LC had no memory to read it.
 * TODO: have core/allocation_test.tl walk this read too, as the TODO
 * in load_roots says. */
static int http_check_certificate (lua_State *L) {
  size_t len;
  const char *der = luaL_checklstring(L, 1, &len);
  ERR_clear_error();
  X509 *crt = read_der((const unsigned char *)der, len);
  if (crt != NULL) {
    X509_free(crt);
    ERR_clear_error();
    return cosmic_done(L);
  }
  bool no_memory;
  uint32_t last = cosmic_aws_drain(&no_memory);
  if (no_memory) return luaL_error(L, "http: no memory to read a certificate");
  char reason[96];
  cosmic_aws_reason(last, reason, sizeof reason,
                    "bytes after it, or an extension it cannot decode");
  char why[160];
  snprintf(why, sizeof why, "not an X.509 certificate AWS-LC can read (%s)", reason);
  lua_pushboolean(L, 0);
  lua_pushstring(L, why);
  return 2;
}

/* roots(): the trust store's certificates, as DER, in a table: under
 * `carried` the binary's own roots, each as [`load_roots`] read it, and
 * under `extra` those $SSL_CERT_FILE added; or `nil, err` when the
 * store could not be made, as `open` would fail. What
 * cosmic/http/init.tl builds a request's own roots from. */
static int http_roots (lua_State *L) {
  const char *trouble = http_ready(L);
  if (trouble != NULL) return failed(L, trouble);
  lua_createtable(L, 0, 2);
  lua_createtable(L, carried_roots, 0);
  lua_newtable(L);
  int carried = 0;
  int extra = 0;
  size_t count = sk_X509_num(root_list);
  for (size_t i = 0; i < count; i++) {
    X509 *crt = sk_X509_value(root_list, i);
    if (!cosmic_tls_push_certificate(L, crt)) {
      return luaL_error(L, "%s", "a root does not encode as DER");
    }
    if (carried < carried_roots) {
      lua_rawseti(L, -3, ++carried);
    } else {
      lua_rawseti(L, -2, ++extra);
    }
  }
  lua_setfield(L, -3, "extra");
  lua_setfield(L, -2, "carried");
  return cosmic_succeeded(L);
}

static void crt_release (void *resource) {
  X509_free(resource);
}

/* The next CERTIFICATE block of `bio`, read as strictly as
 * [`read_der`] reads DER, or NULL when there is none or it is not one;
 * other blocks are passed over. `*found` says whether there was a
 * CERTIFICATE block at all. PEM_read_bio_X509 would take DER with bytes
 * after it, and leave extensions undecoded. */
static X509 *next_pem_certificate (BIO *bio, bool *found) {
  *found = false;
  for (;;) {
    char *name = NULL;
    char *header = NULL;
    unsigned char *der = NULL;
    long der_len = 0;
    if (!PEM_read_bio(bio, &name, &header, &der, &der_len)) return NULL;
    bool certificate = strcmp(name, "CERTIFICATE") == 0;
    X509 *crt = certificate && der_len > 0 ? read_der(der, (size_t)der_len) : NULL;
    OPENSSL_free(name);
    OPENSSL_free(header);
    OPENSSL_free(der);
    if (certificate) {
      *found = true;
      return crt;
    }
  }
}

/* The one certificate of `cert`, `len` bytes of PEM, or NULL with why
 * not in `why`. Sets `*no_memory` when that is why. */
static X509 *read_one_pem (const char *cert, size_t len, char *why, size_t size,
                           bool *no_memory) {
  if (len > INT_MAX) {
    snprintf(why, size, "%s", "too long to be a certificate");
    return NULL;
  }
  BIO *bio = BIO_new_mem_buf(cert, (int)len);
  if (bio == NULL) {
    *no_memory = true;
    return NULL;
  }
  ERR_clear_error();
  bool found;
  X509 *crt = next_pem_certificate(bio, &found);
  /* A second CERTIFICATE block is refused whether it reads or not. */
  bool more = false;
  X509 *second = crt != NULL ? next_pem_certificate(bio, &more) : NULL;
  X509_free(second);
  BIO_free(bio);
  if (crt == NULL) {
    if (ran_out_of_memory()) {
      *no_memory = true;
      return NULL;
    }
    snprintf(why, size, "%s", "not an X.509 certificate AWS-LC can read");
    return NULL;
  }
  ERR_clear_error();
  if (more) {
    X509_free(crt);
    snprintf(why, size, "%s", "more than one certificate");
    return NULL;
  }
  return crt;
}

/* public_key(cert): the DER of the SubjectPublicKeyInfo of `cert`, one
 * certificate as PEM or DER, written as curl writes the peer's key to
 * check a pin against (i2d_X509_PUBKEY), so a pin made of it is one curl
 * matches; or `nil, err` when AWS-LC cannot read it as one. Raises when
 * there was no memory to read it. */
static int http_public_key (lua_State *L) {
  size_t len;
  const char *cert = luaL_checklstring(L, 1, &len);
  struct cosmic_guard *guard = cosmic_guard_push(L, crt_release);
  int pem = len > 0 && strstr(cert, "-----BEGIN CERTIFICATE-----") != NULL;
  char why[160];
  bool no_memory = false;
  X509 *crt;
  if (pem) {
    crt = read_one_pem(cert, len, why, sizeof why, &no_memory);
  } else {
    ERR_clear_error();
    crt = read_der((const unsigned char *)cert, len);
    if (crt == NULL) {
      no_memory = ran_out_of_memory();
      snprintf(why, sizeof why, "%s", "not an X.509 certificate AWS-LC can read");
    }
  }
  if (no_memory) return luaL_error(L, "http: no memory to read a certificate");
  if (crt == NULL) return failed(L, why);
  guard->resource = crt;
  if (!cosmic_tls_push_public_key(L, X509_get_X509_PUBKEY(crt))) {
    lua_pop(L, 1);
    ERR_clear_error();
    return failed(L, "its public key cannot be written");
  }
  return cosmic_succeeded(L);
}

static const luaL_Reg module[] = {
  {"open", http_open},
  {"roots", http_roots},
  {"public_key", http_public_key},
  {"check_certificate", http_check_certificate},
  {"pump_fds", http_pump_fds},
  {"pump", http_pump},
  {NULL, NULL},
};

int cosmic_open_http (lua_State *L) {
  luaL_newmetatable(L, HANDLE_TYPE);
  lua_pushcfunction(L, handle_close);
  lua_setfield(L, -2, "__gc");
  lua_pushcfunction(L, handle_close);
  lua_setfield(L, -2, "__close");
  lua_newtable(L);
  luaL_setfuncs(L, handle_methods, 0);
  lua_setfield(L, -2, "__index");
  lua_pop(L, 1);

  luaL_newlib(L, module);
  return 1;
}
