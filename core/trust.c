/* O_CLOEXEC is POSIX.1-2008, which -std=c11 hides without asking for it;
 * Darwin then hides its own extensions unless asked for them too. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

/* The trust store every TLS connection of core/http.c verifies a peer
 * against, and what Mozilla's root store and OneCRL say of a chain beyond
 * it ([`cosmic_roots_distrust`], which core/tls.c's connections ask too),
 * and the reading of one certificate for cosmic.http
 * (`check_certificate`, `public_key`, `roots`), and the checking of a
 * chain against the caller's own anchors for cosmic.x509
 * (`verify_chain`, `verify_signature`). The curl transfer that
 * uses them is core/http.c's. */

#include "trust.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/digest.h>
#include <openssl/ecdsa.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/sha.h>
#include <openssl/x509.h>

#include "crypto.h"
#include "fail.h"
#include "guard.h"
#include "memory.h"
#include "sqlite3.h"
#include "store.h"
#include "tls.h"

/* The trust store: every CA root the binary's own database carries
 * (`ca_roots`, which internal/build/roots.tl fills from Mozilla's bundle), plus
 * the certificates in $SSL_CERT_FILE when it names a readable file --
 * which is how a TLS-intercepting proxy's own CA gets trusted. Parsed
 * once and kept for the life of the process: core/http.c's `use_roots`
 * hands it to every TLS connection, a proxy's included, of a request
 * that chose no roots of its own (`ca_blob`). `root_list` holds the same
 * certificates in the order they were read, for [`cosmic_trust_roots`]:
 * an X509_STORE gives them back in no set order. */
static X509_STORE *roots;
static STACK_OF(X509) *root_list;

static int roots_ready;

/* A carried root Mozilla trusts for no server certificate issued after a
 * date (`ca_roots.distrust_after`, internal/build/roots.tl): the certificate, its
 * label, and that date as `YYYYMMDDHHMMSS` in UTC. */
struct distrusted {
  X509 *cert;
  char label[96];
  char after[15];
};

/* A certificate Mozilla's OneCRL revokes (`ca_revoked`, internal/build/onecrl.tl):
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
    ERR_clear_error();
    bool found;
    X509 *crt = cosmic_x509_next_pem(bio, &found);
    if (crt != NULL) {
      ok = trust(crt);
      X509_free(crt);
    } else {
      ok = !ran_out_of_memory();
      if (!found) break;
    }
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
    /* An allocation failure is told from a certificate AWS-LC cannot
     * read only by the error it queues: core/allocation_test.tl walks
     * this load and fails a store that drops a root for want of memory. */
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
    trouble = "no CA roots: the binary's database holds none; `cosmic pack "
      "<this program> -o <copy> --refresh cacert` writes a copy that has them";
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

void cosmic_roots_note (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note) {
  STACK_OF(X509) *chain = X509_STORE_CTX_get0_chain(ctx);
  size_t length = chain != NULL ? sk_X509_num(chain) : 0;
  if (length == 0) return;
  const struct distrusted *top = distrusted_of(sk_X509_value(chain, length - 1));
  for (size_t i = length; i-- > 0;) {
    (void)distrust_verdict(sk_X509_value(chain, i), (int)i, top, note);
  }
}

const char *cosmic_trust_ready (lua_State *L) {
  if (roots_ready) return NULL;
  return load_roots(L);
}

X509_STORE *cosmic_trust_store (void) {
  return roots;
}

/* A store of the roots that core/http.c's transfers (`ca_blob`) and
 * core/tls.c's clients choose, kept with the exact bytes it was read
 * from. curl would read every root of a
 * blob again for each new connection, about 23 us a root; a transfer
 * naming the same roots takes the store already made. A lookup compares
 * every byte, so a changed `ca` or list of roots is read into a store of
 * its own and never served an older one. Past CHOSEN_MOST the one used
 * longest ago is dropped: a program that trusts a new `ca` per request
 * holds no more than that. */
#define CHOSEN_MOST 8
struct chosen_store {
  char *pem;
  size_t len;
  X509_STORE *store;
  unsigned long used;
  bool partial;
};
static struct chosen_store chosen[CHOSEN_MOST];
static unsigned long chosen_clock;

#ifdef COSMIC_CHECKED
lua_Integer cosmic_trust_chosen_reads;
#endif

/* A store of every certificate of `pem`, or NULL. With `partial` it has
 * the flags of the trust store and of curl's own store of a blob. Stricter than curl's
 * read of a blob: every block must be a CERTIFICATE that reads as
 * strictly as the trust store's own roots ([`read_der`]), and anything
 * but the clean end of the PEM -- a block that is not closed or not
 * base64, an allocation that failed -- refuses the whole of it, never
 * keeps the certificates read before. */
static X509_STORE *store_of_pem (const char *pem, size_t len, bool partial) {
  if (len == 0 || len > INT_MAX) return NULL;
  ERR_clear_error();
  X509_STORE *store = X509_STORE_new();
  BIO *in = BIO_new_mem_buf(pem, (int)len);
  bool ok = store != NULL && in != NULL &&
    X509_STORE_set_flags(store, X509_V_FLAG_TRUSTED_FIRST | (partial ? X509_V_FLAG_PARTIAL_CHAIN : 0));
  int added = 0;
  while (ok) {
    char *name = NULL;
    char *header = NULL;
    unsigned char *der = NULL;
    long der_len = 0;
    if (!PEM_read_bio(in, &name, &header, &der, &der_len)) {
      uint32_t code = ERR_peek_last_error();
      ok = ERR_GET_LIB(code) == ERR_LIB_PEM && ERR_GET_REASON(code) == PEM_R_NO_START_LINE;
      break;
    }
    X509 *crt = strcmp(name, "CERTIFICATE") == 0 && der_len > 0 ? read_der(der, (size_t)der_len) : NULL;
    OPENSSL_free(name);
    OPENSSL_free(header);
    OPENSSL_free(der);
    ok = crt != NULL && X509_STORE_add_cert(store, crt) == 1;
    if (ok) added++;
    X509_free(crt);
  }
  BIO_free(in);
  ERR_clear_error();
  if (!ok || added == 0) {
    X509_STORE_free(store);
    return NULL;
  }
  return store;
}

X509_STORE *cosmic_trust_chosen_store (const char *pem, size_t len, bool partial) {
  struct chosen_store *slot = NULL;
  for (size_t i = 0; i < CHOSEN_MOST; i++) {
    struct chosen_store *c = &chosen[i];
    if (c->store != NULL && c->partial == partial && c->len == len && memcmp(c->pem, pem, len) == 0) {
      c->used = ++chosen_clock;
      return X509_STORE_up_ref(c->store) ? c->store : NULL;
    }
    /* An empty slot, or else the one used longest ago. */
    if (slot == NULL) {
      slot = c;
    } else if (slot->store != NULL && (c->store == NULL || c->used < slot->used)) {
      slot = c;
    }
  }
#ifdef COSMIC_CHECKED
  cosmic_trust_chosen_reads++;
#endif
  X509_STORE *store = store_of_pem(pem, len, partial);
  if (store == NULL) return NULL;
  char *copy = cosmic_malloc(len);
  /* Without memory for the copy the store serves this connection alone. */
  if (copy == NULL || !X509_STORE_up_ref(store)) {
    cosmic_free(copy);
    return store;
  }
  memcpy(copy, pem, len);
  X509_STORE_free(slot->store);
  cosmic_free(slot->pem);
  *slot = (struct chosen_store){copy, len, store, ++chosen_clock, partial};
  return store;
}

static int failed (lua_State *L, const char *why) {
  lua_pushnil(L);
  lua_pushstring(L, why);
  return 2;
}

/* check_certificate(der): true, "" when AWS-LC reads `der` as one
 * X.509 certificate, as [`load_roots`] reads each of `ca_roots`; false
 * and why when it does not. What `cosmic pack --refresh` holds a
 * new bundle to, so a root the binary would drop is refused before it
 * is written. Raises when AWS-LC had no memory to read it, which
 * core/allocation_test.tl walks. */
int cosmic_trust_check_certificate (lua_State *L) {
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
int cosmic_trust_roots (lua_State *L) {
  const char *trouble = cosmic_trust_ready(L);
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
X509 *cosmic_x509_next_pem (BIO *bio, bool *found) {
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
  X509 *crt = cosmic_x509_next_pem(bio, &found);
  /* A second CERTIFICATE block is refused whether it reads or not. */
  bool more = false;
  X509 *second = crt != NULL ? cosmic_x509_next_pem(bio, &more) : NULL;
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
int cosmic_trust_public_key (lua_State *L) {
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

/* The most certificates a chain, and a set of anchors, may hold. A
 * chain past a few certificates is none a CA issues; the anchors are as
 * many as a root bundle holds, with room to spare. */
enum { chain_max = 16, anchors_max = 4096 };

/* The strings of the list at argument `arg`, at most `max` of them,
 * each pushed on the stack, and how many. Raises on a list that is
 * none, too long or holds anything but strings. */
static int push_strings (lua_State *L, int arg, int max, const char *what) {
  luaL_checktype(L, arg, LUA_TTABLE);
  lua_Integer count = luaL_len(L, arg);
  if (count < 0 || count > max) {
    return luaL_error(L, "x509: %s holds at most %d certificates, not %d", what, max, (int)count);
  }
  luaL_checkstack(L, (int)count, "x509: too many certificates");
  for (lua_Integer i = 1; i <= count; i++) {
    if (lua_rawgeti(L, arg, i) != LUA_TSTRING) {
      return luaL_error(L, "x509: %s[%d] is not a string", what, (int)i);
    }
  }
  return (int)count;
}

/* What one verification holds, released together. */
struct chain_check {
  X509_STORE *store;
  STACK_OF(X509) *untrusted;
  X509 *leaf;
  X509_STORE_CTX *ctx;
};

static void chain_check_free (struct chain_check *check) {
  X509_STORE_CTX_free(check->ctx);
  X509_free(check->leaf);
  sk_X509_pop_free(check->untrusted, X509_free);
  X509_STORE_free(check->store);
  ERR_clear_error();
}

/* The certificate of the string at stack index `at`, or NULL. */
static X509 *read_at (lua_State *L, int at) {
  size_t len;
  const char *der = lua_tolstring(L, at, &len);
  return read_der((const unsigned char *)der, len);
}

/* Fills `check` from the leaf at `chain_at`, the `untrusted` strings
 * after it and the `anchors` strings at `anchors_at`, all on the stack.
 * NULL, or why one is no certificate. Nothing here calls Lua. */
static const char *chain_fill (lua_State *L, struct chain_check *check, int chain_at,
                               int chain, int anchors_at, int anchors, char *why, size_t size) {
  check->store = X509_STORE_new();
  check->untrusted = sk_X509_new_null();
  check->ctx = X509_STORE_CTX_new();
  if (check->store == NULL || check->untrusted == NULL || check->ctx == NULL) return "";
  for (int i = 0; i < anchors; i++) {
    X509 *anchor = read_at(L, anchors_at + i);
    if (anchor == NULL) {
      snprintf(why, size, "anchor %d is not an X.509 certificate AWS-LC can read", i + 1);
      return why;
    }
    int added = X509_STORE_add_cert(check->store, anchor);
    X509_free(anchor);
    if (!added) return "";
  }
  check->leaf = read_at(L, chain_at);
  if (check->leaf == NULL) {
    snprintf(why, size, "%s", "certificate 1 is not an X.509 certificate AWS-LC can read");
    return why;
  }
  for (int i = 1; i < chain; i++) {
    X509 *crt = read_at(L, chain_at + i);
    if (crt == NULL) {
      snprintf(why, size, "certificate %d is not an X.509 certificate AWS-LC can read", i + 1);
      return why;
    }
    if (!sk_X509_push(check->untrusted, crt)) {
      X509_free(crt);
      return "";
    }
  }
  return NULL;
}

/* verify_chain(chain, anchors, at, host?, code_signing?): true, "" when
 * the certificates of `chain` (DER, the leaf first, then any
 * intermediates in any order) chain to one of `anchors` (DER) at `at`,
 * seconds since the epoch, with every signature, validity period, CA
 * constraint and name constraint as RFC 5280 has them; and, when given,
 * the leaf names DNS name `host` and its extended key usage holds
 * id-kp-codeSigning (its subjectAltName alone names it). False and why
 * otherwise. Only a self-issued anchor ends a path: an intermediate
 * among the anchors is not taken as one. No purpose is checked
 * beyond those: what a certificate is for is the caller's to ask.
 * Mozilla's distrust dates and OneCRL are not asked: the anchors are
 * the caller's, not the trust store's. Raises on arguments of the wrong
 * shape and when there was no memory. */
int cosmic_trust_verify_chain (lua_State *L) {
  lua_Integer at = luaL_checkinteger(L, 3);
  size_t host_len = 0;
  const char *host = luaL_optlstring(L, 4, NULL, &host_len);
  /* AWS-LC reads an empty name as no name to check, and refuses one
   * holding a NUL only as it sets up: refuse both here, so a name never
   * goes unchecked. */
  if (host != NULL && (host_len == 0 || memchr(host, 0, host_len) != NULL)) {
    luaL_argerror(L, 4, "x509: a host is a DNS name, neither empty nor holding a NUL");
  }
  bool code_signing = lua_toboolean(L, 5);
  lua_settop(L, 5);
  int chain_at = lua_gettop(L) + 1;
  int chain = push_strings(L, 1, chain_max, "the chain");
  if (chain == 0) luaL_argerror(L, 1, "x509: the chain holds its leaf at least");
  int anchors_at = lua_gettop(L) + 1;
  int anchors = push_strings(L, 2, anchors_max, "the anchors");
  struct chain_check check = {0};
  char why[160];
  ERR_clear_error();
  const char *trouble = chain_fill(L, &check, chain_at, chain, anchors_at, anchors, why, sizeof why);
  if (trouble == NULL && !X509_STORE_CTX_init(check.ctx, check.store, check.leaf, check.untrusted)) {
    trouble = "";
  }
  if (trouble == NULL) {
    X509_STORE_CTX_set_time_posix(check.ctx, 0, (int64_t)at);
    X509_VERIFY_PARAM *param = X509_STORE_CTX_get0_param(check.ctx);
    /* The subjectAltName alone names a host: a leaf with none is not
     * matched by its subject's common name, as RFC 6125 has it. */
    X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
    if (host != NULL && !X509_VERIFY_PARAM_set1_host(param, host, host_len)) {
      trouble = "";
    }
  }
  bool out_of_memory = false;
  if (trouble == NULL && X509_verify_cert(check.ctx) != 1) {
    int error = X509_STORE_CTX_get_error(check.ctx);
    /* Some of AWS-LC's allocations that fail here set this and queue
     * nothing. */
    out_of_memory = error == X509_V_ERR_OUT_OF_MEM;
    int depth = X509_STORE_CTX_get_error_depth(check.ctx);
    snprintf(why, sizeof why, "certificate %d: %s", depth + 1, X509_verify_cert_error_string(error));
    trouble = why;
  }
  if (trouble == NULL && code_signing &&
      ((X509_get_extension_flags(check.leaf) & EXFLAG_XKUSAGE) == 0 ||
       (X509_get_extended_key_usage(check.leaf) & XKU_CODE_SIGN) == 0)) {
    snprintf(why, sizeof why, "%s", "certificate 1 is not for code signing: no id-kp-codeSigning");
    trouble = why;
  }
  bool no_memory = ran_out_of_memory() || out_of_memory;
  chain_check_free(&check);
  if (no_memory) return luaL_error(L, "x509: no memory to verify a chain");
  if (trouble != NULL && trouble[0] == '\0') {
    return luaL_error(L, "x509: AWS-LC could not set up a verification");
  }
  lua_settop(L, 5);
  if (trouble != NULL) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, trouble);
    return 2;
  }
  return cosmic_done(L);
}

/* The digest a name of verify_signature's names, or NULL for "none". */
static const EVP_MD *digest_named (lua_State *L, int arg) {
  static const char *const names[] = {"none", "sha256", "sha384", "sha512", NULL};
  switch (luaL_checkoption(L, arg, NULL, names)) {
    case 1: return EVP_sha256();
    case 2: return EVP_sha384();
    case 3: return EVP_sha512();
    default: return NULL;
  }
}

/* Whether the errors AWS-LC queued since the last ERR_clear_error say
 * memory ran out while checking a signature. Empties the queue. Besides
 * ERR_R_MALLOC_FAILURE, an ECDSA check that cannot grow the buffer it
 * re-encodes the signature in (to refuse one not in DER) says
 * ENCODE_ERROR, and a BN_CTX that cannot grow says
 * TOO_MANY_TEMPORARY_VARIABLES, neither with a malloc failure queued:
 * encoding numbers already decoded fails for want of memory alone. */
static bool signature_out_of_memory (void) {
  bool out = false;
  uint32_t e;
  while ((e = ERR_get_error()) != 0) {
    int lib = ERR_GET_LIB(e);
    int reason = ERR_GET_REASON(e);
    if (reason == ERR_R_MALLOC_FAILURE ||
        (lib == ERR_LIB_ECDSA && reason == ECDSA_R_ENCODE_ERROR) ||
        (lib == ERR_LIB_BN && (reason == BN_R_ENCODE_ERROR || reason == BN_R_TOO_MANY_TEMPORARY_VARIABLES))) {
      out = true;
    }
  }
  return out;
}

/* verify_signature(cert, digest, message, signature): whether
 * `signature` is one of `message` under the public key of `cert`, one
 * certificate as DER: an ECDSA signature as DER (on any curve AWS-LC
 * takes, P-256 and P-384 among them) or an RSA PKCS #1 v1.5 one over
 * `message`'s `digest` ("sha256", "sha384" or "sha512"), or an Ed25519
 * one over `message` itself with `digest` "none". False for a
 * certificate AWS-LC cannot read, a key it cannot use or a signature
 * that does not verify. Raises on another digest name, and when there
 * was no memory to check it. */
int cosmic_trust_verify_signature (lua_State *L) {
  size_t cert_len;
  size_t message_len;
  size_t signature_len;
  const char *cert = luaL_checklstring(L, 1, &cert_len);
  const EVP_MD *md = digest_named(L, 2);
  const char *message = luaL_checklstring(L, 3, &message_len);
  const char *signature = luaL_checklstring(L, 4, &signature_len);
  ERR_clear_error();
  X509 *crt = read_der((const unsigned char *)cert, cert_len);
  EVP_PKEY *key = crt == NULL ? NULL : X509_get0_pubkey(crt);
  bool verified = false;
  /* An Ed25519 key signs the message itself, every other key a digest. */
  bool pure = key != NULL && EVP_PKEY_id(key) == EVP_PKEY_ED25519;
  if (key != NULL && pure == (md == NULL)) {
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    verified = ctx != NULL && EVP_DigestVerifyInit(ctx, NULL, md, NULL, key) == 1 &&
               EVP_DigestVerify(ctx, (const uint8_t *)signature, signature_len,
                                (const uint8_t *)message, message_len) == 1;
    EVP_MD_CTX_free(ctx);
  }
  X509_free(crt);
  if (!verified && signature_out_of_memory()) {
    return luaL_error(L, "x509: no memory to check a signature");
  }
  ERR_clear_error();
  lua_pushboolean(L, verified);
  return 1;
}
