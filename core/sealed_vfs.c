/*
 * An encrypted SQLite database ([`cosmic.sqlite`]'s `key`): a VFS that seals
 * what SQLite writes, and opens what it reads, over the VFS that it would
 * have used. SQLite sees an ordinary database.
 *
 * The seal is XChaCha20-Poly1305 with a random nonce for each write. It is
 * bound to what the bytes are and to their place, so no page passes for
 * another of its file. It does not tell that somebody put back older bytes of
 * the same place, or those of the same place in another file of the key.
 *
 * - The database: pages of 4096 bytes, of which SQLite leaves the last 40
 *   to the seal's tag and nonce, so a sealed page has the size and place of
 *   a plain one. The first 16 bytes of the file, which are the same in
 *   every plain database, say instead that it is sealed, and by which key.
 * - The write-ahead log: each frame is a header, whose checksum would tell
 *   of the page, and a page. The header is sealed by itself, and so is longer
 *   than SQLite's: places in the log are translated.
 * - The rollback journal: its pages are sealed in place, and the checksum
 *   after each is masked. The rest is as it was: how many pages there are,
 *   and which.
 * - A temporary file (a sort, a statement's journal) stays in memory. Without
 *   a key it is a file as SQLite makes it.
 *
 * What stays in sight: the sizes and names of the files, which pages change
 * and when, and, while the database is open or after a crash, the page
 * numbers in the `-shm` file, with a checksum over the whole log.
 *
 * A sealer with no key encrypts nothing. Its seal is a checksum of 8 bytes
 * (XXH64), which is bound to what the bytes are and to their place as the
 * other is. So a byte that the disk changed, or a page that it wrote at
 * another place, fails to be read. It does not stop somebody who changes the
 * file on purpose.
 */

#include "sealed_vfs.h"

#include <string.h>

#include <openssl/aead.h>
#include <openssl/hmac.h>
#include <openssl/mem.h>

#include "crypto.h"

/* Its functions come in here as static ones, without those that allocate:
 * `malloc` is a macro in the core for WebAssembly. */
#define XXH_INLINE_ALL
#define XXH_NO_STREAM
#include "common/xxhash.h"

#define PAGE 4096
#define TAG 16
#define NONCE 24
/* What a seal adds: the tag, then the nonce, or a checksum. */
#define KEY_SEAL (TAG + NONCE)
#define CHECKSUM 8

/* The log as SQLite writes it, and as it is on the disk. */
#define LOG_HEAD 32
#define FRAME_HEAD 24
#define FRAME (FRAME_HEAD + PAGE)

/* The start of a file: 8 bytes that every sealed database has, and 8 that
 * are its key's. */
#define HEAD 16
static const char sealed_head[9] = "cosmic-1";
/* The start of one with checksums. */
static const char checked_head[HEAD + 1] = "cosmic-2checksum";
static const char plain_head[HEAD] = "SQLite format 3";

struct cosmic_sealer {
  /* First, so that SQLite's pointer to the one is a pointer to the other. */
  sqlite3_vfs vfs;
  sqlite3_vfs *below;
  int holders;
  /* Whether it has a key, and how many bytes its seal adds. */
  bool keyed;
  int seal;
  EVP_AEAD_CTX cipher;
  uint8_t mask_key[COSMIC_SHA256_LENGTH];
  uint8_t head[HEAD];
  enum cosmic_sealed_refusal refusal;
  /* A page on its way to or from the disk. */
  uint8_t page[PAGE];
  char name[32];
};

/* What a file is. TEMPORARY has nothing below, and AS_IT_IS no seal. */
enum kind { DATABASE, LOG, JOURNAL, AS_IT_IS, TEMPORARY };

struct sealed_file {
  sqlite3_file base;
  struct cosmic_sealer *sealer;
  sqlite3_file *below;
  enum kind kind;
  /* The lock level held on a database, and its size, or -1 where another
   * connection may have changed it: SQLite asks for the size before it copies
   * the log to the database, and writes to it otherwise under its lock. */
  int level;
  sqlite3_int64 extent;
  /* Of a journal: the number that the last call read or wrote, a page's
   * where a page comes next, and where that number ended; then where the
   * page of the last call ended, and the mask of the checksum there. Zero
   * where the last call was another. */
  uint32_t number;
  sqlite3_int64 number_end, page_end;
  uint8_t mask[4];
  /* Of a journal: where its magic number ended, if the last call read that,
   * and whether its pages may be there in part, as no sync told that they are
   * whole. Then the place of the header that this connection wrote last, while
   * it has no number of pages yet, or -1; and whether a page was written since
   * the last sync. */
  sqlite3_int64 magic_end, open_header;
  bool unsynced, page_unsynced;
  /* The bytes of a temporary file. */
  uint8_t *bytes;
  sqlite3_int64 size, room;
};

/* What a seal is bound to. */
enum use { FOR_PAGE, FOR_JOURNAL, FOR_LOG_HEAD, FOR_FRAME_HEAD, FOR_FRAME_PAGE };
#define BOUND 9

static void bind_to (uint8_t bound[BOUND], enum use use, uint64_t place) {
  bound[0] = (uint8_t)use;
  for (int i = 0; i < 8; i++) bound[1 + i] = (uint8_t)(place >> (8 * i));
}

/* What a page holds beside its seal. */
static int body_of (const struct cosmic_sealer *s) { return PAGE - s->seal; }

static void checksum (uint8_t out[CHECKSUM], enum use use, uint64_t place, const uint8_t *bytes, size_t length) {
  uint64_t sum = XXH64(bytes, length, (uint64_t)use << 56 ^ place);
  for (int i = 0; i < CHECKSUM; i++) out[i] = (uint8_t)(sum >> (8 * i));
}

/* Seals `length` bytes at `from` into `to`, which gets the bytes of the seal
 * more. */
static bool seal (struct cosmic_sealer *s, enum use use, uint64_t place, uint8_t *to, const uint8_t *from,
                  size_t length) {
  if (!s->keyed) {
    memcpy(to, from, length);
    checksum(to + length, use, place, to, length);
    return true;
  }
  uint8_t bound[BOUND];
  size_t made = 0;
  bind_to(bound, use, place);
  uint8_t *nonce = to + length + TAG;
  return cosmic_entropy(nonce, NONCE) == 0 &&
         EVP_AEAD_CTX_seal(&s->cipher, to, &made, length + TAG, nonce, NONCE, from, length, bound, sizeof bound) == 1;
}

/* Opens in place `length` bytes and their seal, which become zeros. */
static bool unseal (struct cosmic_sealer *s, enum use use, uint64_t place, uint8_t *at, size_t length) {
  bool done = false;
  if (s->keyed) {
    uint8_t bound[BOUND];
    size_t made = 0;
    bind_to(bound, use, place);
    done = EVP_AEAD_CTX_open(&s->cipher, at, &made, length, at + length + TAG, NONCE, at, length + TAG, bound,
                             sizeof bound) == 1;
    if (!done) ERR_clear_error();
  }
  else {
    uint8_t sum[CHECKSUM];
    checksum(sum, use, place, at, length);
    done = memcmp(sum, at + length, CHECKSUM) == 0;
  }
  memset(done ? at + length : at, 0, (size_t)s->seal + (done ? 0 : length));
  return done;
}

static int read_below (struct sealed_file *f, void *to, int amount, sqlite3_int64 at) {
  return f->below->pMethods->xRead(f->below, to, amount, at);
}

static int write_below (struct sealed_file *f, const void *from, int amount, sqlite3_int64 at) {
  return f->below->pMethods->xWrite(f->below, from, amount, at);
}

/* Reads page `number`, from 0, of the database into `to`, of PAGE bytes. */
static int read_page (struct sealed_file *f, uint8_t *to, sqlite3_int64 number) {
  int rc = read_below(f, to, PAGE, number * PAGE);
  if (rc != SQLITE_OK) {
    memset(to, 0, PAGE);
    return rc;
  }
  size_t clear = number == 0 ? HEAD : 0;
  if (!unseal(f->sealer, FOR_PAGE, (uint64_t)number, to + clear, (size_t)body_of(f->sealer) - clear)) {
    memset(to, 0, PAGE);
    return SQLITE_IOERR_DATA;
  }
  if (number == 0) memcpy(to, plain_head, HEAD);
  return SQLITE_OK;
}

static int read_database (struct sealed_file *f, uint8_t *to, int amount, sqlite3_int64 at) {
  int from = (int)(at % PAGE);
  if (amount == PAGE && from == 0) return read_page(f, to, at / PAGE);
  if (amount > PAGE - from) return SQLITE_IOERR_READ;
  uint8_t *page = f->sealer->page;
  int rc = read_page(f, page, at / PAGE);
  memcpy(to, page + from, (size_t)amount);
  OPENSSL_cleanse(page, PAGE);
  /* SQLite reads the header with no lock as it opens a database, when
   * another may be writing it, and reads it again under one. */
  if (rc == SQLITE_IOERR_DATA && f->level == SQLITE_LOCK_NONE) return SQLITE_IOERR_SHORT_READ;
  return rc;
}

static int sealed_size (sqlite3_file *file, sqlite3_int64 *out);

/* Writes sealed pages of zeros from the database's end to `at`. SQLite may
 * write a page past the end and later read one before it that it never wrote,
 * as one it gave up; a hole there would not open. */
static int fill_to (struct sealed_file *f, sqlite3_int64 at) {
  static const uint8_t zeros[PAGE];
  if (f->extent < 0) {
    int rc = sealed_size(&f->base, &f->extent);
    if (rc != SQLITE_OK) return rc;
  }
  uint8_t *page = f->sealer->page;
  for (sqlite3_int64 end = f->extent - f->extent % PAGE; end < at; end += PAGE) {
    /* The first page is SQLite's to write: its head is in sight. */
    if (end == 0) continue;
    if (!seal(f->sealer, FOR_PAGE, (uint64_t)(end / PAGE), page, zeros, (size_t)body_of(f->sealer))) return SQLITE_IOERR_WRITE;
    int rc = write_below(f, page, PAGE, end);
    if (rc != SQLITE_OK) return rc;
  }
  if (at + PAGE > f->extent) f->extent = at + PAGE;
  return SQLITE_OK;
}

static int write_database (struct sealed_file *f, const uint8_t *from, int amount, sqlite3_int64 at) {
  if (amount != PAGE || at % PAGE != 0) return SQLITE_IOERR_WRITE;
  size_t clear = at == 0 ? HEAD : 0;
  /* Bytes 16 and 17 are the size of a page, and byte 20 the room that every
   * page has at its end: with another size, or less room, as after a VACUUM
   * that changes them, the seal would take the place of content. */
  if (at == 0 && (memcmp(from, plain_head, HEAD) != 0 || from[16] != PAGE >> 8 || from[17] != 0 || from[20] != f->sealer->seal))
    return SQLITE_IOERR_WRITE;
  int rc = fill_to(f, at);
  if (rc != SQLITE_OK) return rc;
  uint8_t *page = f->sealer->page;
  if (!seal(f->sealer, FOR_PAGE, (uint64_t)(at / PAGE), page + clear, from + clear,
            (size_t)body_of(f->sealer) - clear))
    return SQLITE_IOERR_WRITE;
  if (at == 0) memcpy(page, f->sealer->head, HEAD);
  rc = write_below(f, page, PAGE, at);
  if (rc != SQLITE_OK) f->extent = -1;
  return rc;
}

/* Where the frame that `at` is in begins on the disk. */
static sqlite3_int64 frame_place (const struct cosmic_sealer *s, sqlite3_int64 at) {
  return LOG_HEAD + s->seal + (at - LOG_HEAD) / FRAME * (FRAME + s->seal);
}

/* Reads what is sealed at the place `at` of the log, and is `*length`
 * bytes from there, into the sealer's page: the log's header, a frame's or
 * its page. `*from` is where in it `at` is. */
static int read_part (struct sealed_file *f, sqlite3_int64 at, int *from, int *length) {
  uint8_t *page = f->sealer->page;
  sqlite3_int64 place = 0;
  enum use use = FOR_LOG_HEAD;
  uint64_t number = 0;
  int body = LOG_HEAD;
  *from = (int)at;
  if (at >= LOG_HEAD) {
    int in_frame = (int)((at - LOG_HEAD) % FRAME);
    bool head = in_frame < FRAME_HEAD;
    place = frame_place(f->sealer, at) + (head ? 0 : FRAME_HEAD + f->sealer->seal);
    use = head ? FOR_FRAME_HEAD : FOR_FRAME_PAGE;
    number = (uint64_t)((at - LOG_HEAD) / FRAME);
    body = head ? FRAME_HEAD : body_of(f->sealer);
    *from = head ? in_frame : in_frame - FRAME_HEAD;
  }
  *length = (use == FOR_FRAME_PAGE ? PAGE : body) - *from;
  int rc = read_below(f, page, body + f->sealer->seal, place);
  if (rc == SQLITE_OK && !unseal(f->sealer, use, number, page, (size_t)body)) rc = SQLITE_IOERR_DATA;
  return rc;
}

static int read_log (struct sealed_file *f, uint8_t *to, int amount, sqlite3_int64 at) {
  /* SQLite reads the log's header, and a frame with its page, to see how far
   * the log is whole: one that was not written to its end is then no error,
   * but what no log holds. */
  bool looks = (at == 0 && amount == LOG_HEAD) ||
               (at >= LOG_HEAD && (at - LOG_HEAD) % FRAME == 0 && amount == FRAME);
  int rc = SQLITE_OK;
  for (int done = 0; done < amount && rc == SQLITE_OK;) {
    int from, length;
    rc = read_part(f, at + done, &from, &length);
    if (length > amount - done) length = amount - done;
    memcpy(to + done, f->sealer->page + from, (size_t)length);
    done += length;
  }
  OPENSSL_cleanse(f->sealer->page, PAGE);
  if (rc == SQLITE_OK) return SQLITE_OK;
  memset(to, 0, (size_t)amount);
  return looks && rc == SQLITE_IOERR_DATA ? SQLITE_OK : rc;
}

static int write_log (struct sealed_file *f, const uint8_t *from, int amount, sqlite3_int64 at) {
  uint8_t *page = f->sealer->page;
  if (at == 0 && amount == LOG_HEAD) {
    if (!seal(f->sealer, FOR_LOG_HEAD, 0, page, from, LOG_HEAD)) return SQLITE_IOERR_WRITE;
    return write_below(f, page, LOG_HEAD + f->sealer->seal, 0);
  }
  if (at < LOG_HEAD) return SQLITE_IOERR_WRITE;
  uint64_t number = (uint64_t)((at - LOG_HEAD) / FRAME);
  int in_frame = (int)((at - LOG_HEAD) % FRAME);
  if (in_frame == 0 && amount == FRAME_HEAD) {
    if (!seal(f->sealer, FOR_FRAME_HEAD, number, page, from, FRAME_HEAD)) return SQLITE_IOERR_WRITE;
    return write_below(f, page, FRAME_HEAD + f->sealer->seal, frame_place(f->sealer, at));
  }
  if (in_frame != FRAME_HEAD || amount != PAGE) return SQLITE_IOERR_WRITE;
  if (!seal(f->sealer, FOR_FRAME_PAGE, number, page, from, (size_t)body_of(f->sealer))) return SQLITE_IOERR_WRITE;
  return write_below(f, page, PAGE, frame_place(f->sealer, at) + FRAME_HEAD + f->sealer->seal);
}

/* Takes note of the sealed page `page` of the journal, which ends at `end`,
 * by its nonce. Without a key the checksum after it is in sight, as the page
 * is. */
static bool journal_page (struct sealed_file *f, sqlite3_int64 end, const uint8_t page[PAGE]) {
  if (!f->sealer->keyed) return true;
  const uint8_t *nonce = page + PAGE - NONCE;
  uint8_t digest[COSMIC_SHA256_LENGTH];
  unsigned length = 0;
  if (HMAC(EVP_sha256(), f->sealer->mask_key, sizeof f->sealer->mask_key, nonce, NONCE, digest, &length) == NULL)
    return false;
  memcpy(f->mask, digest, sizeof f->mask);
  f->page_end = end;
  return true;
}

static void mask (const struct sealed_file *f, uint8_t checksum[4]) {
  for (int i = 0; i < 4; i++) checksum[i] ^= f->mask[i];
}

/* Takes note of the four bytes that end at `end`, which may be the number
 * of the page after them. */
static void journal_number (struct sealed_file *f, const uint8_t bytes[4], sqlite3_int64 end) {
  f->number = (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 | (uint32_t)bytes[2] << 8 | bytes[3];
  f->number_end = end;
}

/* A page's number comes just before it and its checksum just after, in calls
 * of their own; nothing else in a journal is a page long, as SQLite takes the
 * sector to be 512 bytes (sealed_characteristics). */
static int read_journal (struct sealed_file *f, uint8_t *to, int amount, sqlite3_int64 at) {
  sqlite3_int64 number_end = f->number_end, page_end = f->page_end, magic_end = f->magic_end;
  f->number_end = f->page_end = f->magic_end = 0;
  int rc = read_below(f, to, amount, at);
  if (rc != SQLITE_OK) return rc;
  if (amount == 8) f->magic_end = at + 8;
  if (amount == PAGE) {
    if (number_end != at || !journal_page(f, at + PAGE, to)) return SQLITE_IOERR_READ;
    /* The header has the number of the pages that a sync made whole, and
     * SQLite reads no others: one that does not open has changed since. SQLite
     * must not take that for the end of the journal, or it would undo half a
     * transaction. Such a page is the end, as one whose checksum is wrong is to
     * SQLite, if the number is all ones, as there were no syncs, or is not there
     * yet: SQLite then takes what an older transaction left for pages too. */
    bool may_end = f->unsynced || (f->open_header >= 0 && at > f->open_header);
    return unseal(f->sealer, FOR_JOURNAL, f->number, to, (size_t)body_of(f->sealer)) ? SQLITE_OK
      : may_end ? SQLITE_IOERR_SHORT_READ : SQLITE_IOERR_DATA;
  }
  if (amount == 4 && magic_end != 0 && at == magic_end) {
    f->unsynced = memcmp(to, "\xff\xff\xff\xff", 4) == 0;
    /* This header has its number, or another connection wrote it. */
    if (at - 8 >= f->open_header) f->open_header = -1;
  }
  if (amount == 4 && at == page_end) mask(f, to);
  else if (amount == 4) journal_number(f, to, at + 4);
  return SQLITE_OK;
}

/* A header of the journal as SQLite first writes it, a sector long, and its
 * magic number with the number of its pages, which it writes before a sync. */
#define JOURNAL_HEAD 512
#define JOURNAL_COUNT 12

static int sealed_sync (sqlite3_file *file, int flags);

static int write_journal (struct sealed_file *f, const uint8_t *from, int amount, sqlite3_int64 at) {
  sqlite3_int64 number_end = f->number_end, page_end = f->page_end;
  f->number_end = f->page_end = 0;
  if (amount == PAGE) {
    uint8_t *page = f->sealer->page;
    if (number_end != at || !seal(f->sealer, FOR_JOURNAL, f->number, page, from, (size_t)body_of(f->sealer)) ||
        !journal_page(f, at + PAGE, page))
      return SQLITE_IOERR_WRITE;
    f->page_unsynced = true;
    return write_below(f, page, PAGE, at);
  }
  if (amount == 4 && at == page_end) {
    uint8_t checksum[4];
    memcpy(checksum, from, sizeof checksum);
    mask(f, checksum);
    return write_below(f, checksum, sizeof checksum, at);
  }
  if (amount == 4) journal_number(f, from, at + 4);
  if (amount == JOURNAL_HEAD) f->open_header = at;
  if (amount == JOURNAL_COUNT && at == f->open_header) {
    /* With `synchronous` NORMAL, SQLite syncs the pages and their number
     * together. A crash could then leave the number and a part of a page. */
    if (f->page_unsynced) {
      int rc = sealed_sync(&f->base, SQLITE_SYNC_NORMAL);
      if (rc != SQLITE_OK) return rc;
    }
    f->open_header = -1;
  }
  return write_below(f, from, amount, at);
}

static int read_temporary (const struct sealed_file *f, uint8_t *to, int amount, sqlite3_int64 at) {
  sqlite3_int64 there = at < f->size ? f->size - at : 0;
  if (there > amount) there = amount;
  if (there > 0) memcpy(to, f->bytes + at, (size_t)there);
  if (there == amount) return SQLITE_OK;
  memset(to + there, 0, (size_t)(amount - there));
  return SQLITE_IOERR_SHORT_READ;
}

static int write_temporary (struct sealed_file *f, const uint8_t *from, int amount, sqlite3_int64 at) {
  sqlite3_int64 end = at + amount;
  if (end > f->room) {
    sqlite3_int64 room = f->room * 2 > end ? f->room * 2 : end;
    if (room < 65536) room = 65536;
    uint8_t *bytes = sqlite3_malloc64((sqlite3_uint64)room);
    if (bytes == NULL) return SQLITE_IOERR_NOMEM;
    if (f->size > 0) {
      memcpy(bytes, f->bytes, (size_t)f->size);
      OPENSSL_cleanse(f->bytes, (size_t)f->size);
    }
    sqlite3_free(f->bytes);
    f->bytes = bytes;
    f->room = room;
  }
  if (at > f->size) memset(f->bytes + f->size, 0, (size_t)(at - f->size));
  memcpy(f->bytes + at, from, (size_t)amount);
  if (end > f->size) f->size = end;
  return SQLITE_OK;
}

static int sealed_read (sqlite3_file *file, void *to, int amount, sqlite3_int64 at) {
  struct sealed_file *f = (struct sealed_file *)file;
  switch (f->kind) {
    case DATABASE: return read_database(f, to, amount, at);
    case LOG: return read_log(f, to, amount, at);
    case JOURNAL: return read_journal(f, to, amount, at);
    case TEMPORARY: return read_temporary(f, to, amount, at);
    default: return read_below(f, to, amount, at);
  }
}

static int sealed_write (sqlite3_file *file, const void *from, int amount, sqlite3_int64 at) {
  struct sealed_file *f = (struct sealed_file *)file;
  switch (f->kind) {
    case DATABASE: return write_database(f, from, amount, at);
    case LOG: return write_log(f, from, amount, at);
    case JOURNAL: return write_journal(f, from, amount, at);
    case TEMPORARY: return write_temporary(f, from, amount, at);
    default: return write_below(f, from, amount, at);
  }
}

static int sealed_truncate (sqlite3_file *file, sqlite3_int64 size) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (f->kind == TEMPORARY) {
    if (size < f->size) f->size = size;
    return SQLITE_OK;
  }
  f->extent = -1;
  if (f->kind == LOG) size = size < LOG_HEAD ? 0 : frame_place(f->sealer, size);
  return f->below->pMethods->xTruncate(f->below, size);
}

static int sealed_size (sqlite3_file *file, sqlite3_int64 *out) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (f->kind == TEMPORARY) {
    *out = f->size;
    return SQLITE_OK;
  }
  int rc = f->below->pMethods->xFileSize(f->below, out);
  if (rc == SQLITE_OK && f->kind == LOG)
    *out = *out < LOG_HEAD + f->sealer->seal ? 0
      : LOG_HEAD + (*out - LOG_HEAD - f->sealer->seal) / (FRAME + f->sealer->seal) * FRAME;
  f->extent = rc == SQLITE_OK ? *out : -1;
  return rc;
}

static int sealed_sync (sqlite3_file *file, int flags) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (f->kind == TEMPORARY) return SQLITE_OK;
  int rc = f->below->pMethods->xSync(f->below, flags);
  if (rc == SQLITE_OK) f->page_unsynced = false;
  return rc;
}

static int sealed_close (sqlite3_file *file) {
  struct sealed_file *f = (struct sealed_file *)file;
  int rc = SQLITE_OK;
  if (f->below != NULL) {
    if (f->below->pMethods != NULL) rc = f->below->pMethods->xClose(f->below);
    sqlite3_free(f->below);
  }
  if (f->size > 0) OPENSSL_cleanse(f->bytes, (size_t)f->size);
  sqlite3_free(f->bytes);
  cosmic_sealer_release(f->sealer);
  return rc;
}

static int sealed_lock (sqlite3_file *file, int level) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (f->kind == TEMPORARY) return SQLITE_OK;
  if (f->level < SQLITE_LOCK_RESERVED) f->extent = -1;
  int rc = f->below->pMethods->xLock(f->below, level);
  if (rc == SQLITE_OK && level > f->level) f->level = level;
  return rc;
}

static int sealed_unlock (sqlite3_file *file, int level) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (level < f->level) f->level = level;
  f->extent = -1;
  return f->kind == TEMPORARY ? SQLITE_OK : f->below->pMethods->xUnlock(f->below, level);
}

static int sealed_check_reserved (sqlite3_file *file, int *out) {
  struct sealed_file *f = (struct sealed_file *)file;
  *out = 0;
  return f->kind == TEMPORARY ? SQLITE_OK : f->below->pMethods->xCheckReservedLock(f->below, out);
}

static int sealed_control (sqlite3_file *file, int op, void *arg) {
  struct sealed_file *f = (struct sealed_file *)file;
  return f->kind == TEMPORARY ? SQLITE_NOTFOUND : f->below->pMethods->xFileControl(f->below, op, arg);
}

/* A part of a page cannot be read alone, nor written past SQLite's own
 * journal. That a write harms nothing beside it is what SQLite takes of every
 * VFS of cosmic's; with it the log has no padding, and the journal's sector is
 * 512 bytes, so a page in it is told by its length. */
static int sealed_characteristics (sqlite3_file *file) {
  struct sealed_file *f = (struct sealed_file *)file;
  if (f->kind == TEMPORARY) return SQLITE_IOCAP_POWERSAFE_OVERWRITE;
  int has = f->below->pMethods->xDeviceCharacteristics(f->below);
  return (has & ~(SQLITE_IOCAP_SUBPAGE_READ | SQLITE_IOCAP_BATCH_ATOMIC)) | SQLITE_IOCAP_POWERSAFE_OVERWRITE;
}

static int sealed_shm_map (sqlite3_file *file, int region, int size, int extend, void volatile **out) {
  sqlite3_file *below = ((struct sealed_file *)file)->below;
  return below->pMethods->xShmMap(below, region, size, extend, out);
}

static int sealed_shm_lock (sqlite3_file *file, int offset, int count, int flags) {
  sqlite3_file *below = ((struct sealed_file *)file)->below;
  return below->pMethods->xShmLock(below, offset, count, flags);
}

static void sealed_shm_barrier (sqlite3_file *file) {
  sqlite3_file *below = ((struct sealed_file *)file)->below;
  below->pMethods->xShmBarrier(below);
}

static int sealed_shm_unmap (sqlite3_file *file, int gone) {
  sqlite3_file *below = ((struct sealed_file *)file)->below;
  return below->pMethods->xShmUnmap(below, gone);
}

#define SEALED_METHODS(version) { \
  .iVersion = version, \
  .xClose = sealed_close, \
  .xRead = sealed_read, \
  .xWrite = sealed_write, \
  .xTruncate = sealed_truncate, \
  .xSync = sealed_sync, \
  .xFileSize = sealed_size, \
  .xLock = sealed_lock, \
  .xUnlock = sealed_unlock, \
  .xCheckReservedLock = sealed_check_reserved, \
  .xFileControl = sealed_control, \
  .xDeviceCharacteristics = sealed_characteristics, \
  .xShmMap = sealed_shm_map, \
  .xShmLock = sealed_shm_lock, \
  .xShmBarrier = sealed_shm_barrier, \
  .xShmUnmap = sealed_shm_unmap, \
}

/* The second has the memory that a write-ahead log's readers share. */
static const sqlite3_io_methods sealed_methods = SEALED_METHODS(1);
static const sqlite3_io_methods shared_methods = SEALED_METHODS(2);

/* SQLite's own VFS's open, and whether a sealer is what calls it now. */
static int (*open_plain)(sqlite3_vfs *, sqlite3_filename, sqlite3_file *, int, int *);
static bool by_key;

/* Whether `head` is that of a database with checksums, also if a few of its
 * bytes changed: SQLite would take the log of that one for an empty one, and
 * remove it. */
static bool looks_checked (const uint8_t head[HEAD]) {
  int same = 0;
  for (int i = 0; i < HEAD; i++) same += head[i] == (uint8_t)checked_head[i];
  return same >= HEAD - 4;
}

int cosmic_sealed_look (sqlite3_file *file, int flags) {
  uint8_t head[HEAD] = {0};
  if (by_key || (flags & SQLITE_OPEN_MAIN_DB) == 0) return SQLITE_OK;
  int rc = file->pMethods->xRead(file, head, HEAD, 0);
  /* What else a read meets is for SQLite's own first read. */
  bool sealed = memcmp(head, sealed_head, HEAD / 2) == 0 || looks_checked(head);
  return rc == SQLITE_OK && sealed ? SQLITE_NOTADB : SQLITE_OK;
}

static int watched_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags, int *out_flags) {
  int rc = open_plain(vfs, name, file, flags, out_flags);
  if (rc != SQLITE_OK) return rc;
  rc = cosmic_sealed_look(file, flags);
  if (rc != SQLITE_OK) {
    file->pMethods->xClose(file);
    file->pMethods = NULL;
  }
  return rc;
}

void cosmic_sealed_watch (void) {
  if (open_plain != NULL) return;
  sqlite3_vfs *own = sqlite3_vfs_find(NULL);
  open_plain = own->xOpen;
  own->xOpen = watched_open;
}

/* SQLITE_OK where the database file `f` is one that this sealer opens, or has yet
 * to be written. This comes before all else: where the key is another, the pages of
 * a journal that a crash left would pass for its end, and SQLite would remove
 * it. */
static int fits (struct sealed_file *f) {
  static const uint8_t none[HEAD];
  uint8_t head[HEAD] = {0};
  int rc = read_below(f, head, HEAD, 0);
  if (rc != SQLITE_OK && rc != SQLITE_IOERR_SHORT_READ) return rc;
  if (memcmp(head, f->sealer->head, HEAD) == 0 || memcmp(head, none, HEAD) == 0) return SQLITE_OK;
  f->sealer->refusal = memcmp(head, sealed_head, HEAD / 2) == 0 ? COSMIC_SEALED_OTHER_KEY
    : memcmp(head, plain_head, HEAD) == 0 ? COSMIC_SEALED_PLAIN : COSMIC_SEALED_UNKNOWN;
  return SQLITE_NOTADB;
}

static int sealed_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags, int *out_flags) {
  struct cosmic_sealer *s = (struct cosmic_sealer *)vfs;
  struct sealed_file *f = (struct sealed_file *)file;
  memset(f, 0, sizeof *f);
  if ((flags & SQLITE_OPEN_MAIN_DB) != 0) f->kind = DATABASE;
  else if ((flags & SQLITE_OPEN_WAL) != 0) f->kind = LOG;
  else if ((flags & SQLITE_OPEN_MAIN_JOURNAL) != 0) f->kind = JOURNAL;
  else if ((flags & SQLITE_OPEN_SUPER_JOURNAL) != 0) f->kind = AS_IT_IS;
  else f->kind = TEMPORARY;
  /* A database with no name is a temporary one. */
  if (name == NULL) f->kind = TEMPORARY;
  if (f->kind == TEMPORARY && !s->keyed) f->kind = AS_IT_IS;
  if (f->kind == TEMPORARY) {
    if (out_flags != NULL) *out_flags = flags;
  }
  else {
    f->below = sqlite3_malloc64((sqlite3_uint64)s->below->szOsFile);
    if (f->below == NULL) return SQLITE_NOMEM;
    memset(f->below, 0, (size_t)s->below->szOsFile);
    /* To open a file in a volume can open the journal of the volume's own
     * encrypted database. */
    bool before = by_key;
    by_key = true;
    int rc = s->below->xOpen(s->below, name, f->below, flags, out_flags);
    by_key = before;
    f->sealer = s;
    if (rc == SQLITE_OK && f->kind == DATABASE) rc = fits(f);
    if (rc != SQLITE_OK) {
      if (f->below->pMethods != NULL) f->below->pMethods->xClose(f->below);
      sqlite3_free(f->below);
      f->below = NULL;
      return rc;
    }
  }
  f->sealer = s;
  f->extent = f->open_header = -1;
  s->holders++;
  bool shares = f->kind == DATABASE && f->below->pMethods->iVersion >= 2 && f->below->pMethods->xShmMap != NULL;
  f->base.pMethods = shares ? &shared_methods : &sealed_methods;
  return SQLITE_OK;
}

/* 32 bytes that are the key's for one use, told by its name. */
static bool derive (uint8_t out[COSMIC_SHA256_LENGTH], const uint8_t key[COSMIC_SEAL_KEY], const char *use) {
  unsigned length = 0;
  return HMAC(EVP_sha256(), key, COSMIC_SEAL_KEY, (const uint8_t *)use, strlen(use), out, &length) != NULL;
}

struct cosmic_sealer *cosmic_sealer_new (const uint8_t *key, const char *name) {
  struct cosmic_sealer *s = sqlite3_malloc64(sizeof *s);
  if (s == NULL) return NULL;
  memset(s, 0, sizeof *s);
  bool made = true;
  s->keyed = key != NULL;
  s->seal = s->keyed ? KEY_SEAL : CHECKSUM;
  if (s->keyed) {
    uint8_t own[COSMIC_SHA256_LENGTH];
    made = derive(own, key, "cosmic sealed database 1: bytes") &&
      EVP_AEAD_CTX_init(&s->cipher, EVP_aead_xchacha20_poly1305(), own, sizeof own, TAG, NULL) == 1 &&
      derive(s->mask_key, key, "cosmic sealed database 1: checksums") &&
      derive(own, key, "cosmic sealed database 1: name of the key");
    memcpy(s->head, sealed_head, HEAD / 2);
    memcpy(s->head + HEAD / 2, own, HEAD / 2);
    OPENSSL_cleanse(own, sizeof own);
  }
  else memcpy(s->head, checked_head, HEAD);
  s->holders = 1;
  s->below = sqlite3_vfs_find(NULL);
  s->vfs = *s->below;
  s->vfs.pNext = NULL;
  s->vfs.szOsFile = (int)sizeof(struct sealed_file);
  s->vfs.xOpen = sealed_open;
  sqlite3_snprintf((int)sizeof s->name, s->name, "sealed-%p", (void *)s);
  s->vfs.zName = name != NULL ? name : s->name;
  if (made && sqlite3_vfs_register(&s->vfs, name != NULL) == SQLITE_OK) return s;
  cosmic_sealer_release(s);
  return NULL;
}

void cosmic_sealer_release (void *sealer) {
  struct cosmic_sealer *s = sealer;
  if (s == NULL || --s->holders > 0) return;
  sqlite3_vfs_unregister(&s->vfs);
  if (s->keyed) EVP_AEAD_CTX_cleanup(&s->cipher);
  OPENSSL_cleanse(s, sizeof *s);
  sqlite3_free(s);
}

const char *cosmic_sealer_name (const struct cosmic_sealer *sealer) { return sealer->vfs.zName; }

enum cosmic_sealed_refusal cosmic_sealer_refusal (const struct cosmic_sealer *sealer) { return sealer->refusal; }

int cosmic_sealed_room (sqlite3 *db, const struct cosmic_sealer *sealer) {
  int bytes = sealer != NULL ? sealer->seal : 0;
  return sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &bytes);
}
