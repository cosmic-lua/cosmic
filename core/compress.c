#include "compress.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "check.h"
#include "fail.h"
#include "fault.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"
#include "miniz.h"
#include "unzstd.h"
#include "words.h"
#include "wuffs.h"

/* For the *_advanced constructors, which take the allocator below. */
#define ZSTD_STATIC_LINKING_ONLY
#include "zstd.h"

#define STREAM_TYPE "cosmic.compress.stream"

/* How many bytes of output one decoder `update` returns when the caller
 * names no limit of its own. */
#define DEFAULT_MAX_OUT ((lua_Integer)1 << 20)

/* The xz decoder's memory ceiling when the caller names none: enough
 * for any preset xz itself writes (-9e needs 64 MiB of dictionary) with
 * room to spare, and far short of what a hostile header could ask. */
#define DEFAULT_XZ_MEMLIMIT ((lua_Integer)256 << 20)

/* The zstd decoder's window ceiling when the caller names none: zstd's
 * own default (ZSTD_WINDOWLOG_LIMIT_DEFAULT), which every level the
 * `zstd` command writes without --long or --ultra fits. */
#define DEFAULT_ZSTD_WINDOW ((lua_Integer)1 << 27)

/* The zstd encoder's levels: those the `zstd` command takes without
 * --ultra. 20 to 22 ask for far more memory to write and to read. */
#define MAX_ZSTD_LEVEL 19
#define DEFAULT_ZSTD_LEVEL 3

/* The most output one library call is offered at a time, and the size of
 * the scratch buffer a stream owns for it. The library writes there and
 * only the bytes it gave are added to the update's buffer: reserving a
 * slice in a luaL_Buffer instead makes it box a whole slice on every
 * update, however little that gives. */
#define CODEC_SLICE ((size_t)1 << 16)

typedef enum {
  OP_INFLATE,
  OP_DEFLATE,
  OP_BZ2,
  OP_XZ,
  OP_ZSTD,        /* the zstd decoder */
  OP_ZSTD_ENCODE, /* the zstd encoder */
} stream_op;

typedef enum {
  FMT_RAW,
  FMT_ZLIB,
  FMT_GZIP,
} stream_format;

/* Where a decoder is, member by member. gzip, bzip2, xz and zstd all
 * allow one member (stream, or zstd frame) after another; raw deflate
 * and zlib are exactly one member. */
typedef enum {
  PH_BETWEEN,  /* looking for the next member's magic */
  PH_MEMBER,   /* inside a member */
  PH_TRAILING, /* past the end: every further byte belongs to `rest` */
} phase;

/* The gzip framing around a member's deflate body, parsed by hand
 * across `update` calls. */
typedef enum {
  GZ_FIXED,   /* the ten fixed header bytes */
  GZ_XLEN,    /* FEXTRA's two-byte length */
  GZ_EXTRA,   /* FEXTRA's body */
  GZ_NAME,    /* FNAME, through its NUL */
  GZ_COMMENT, /* FCOMMENT, through its NUL */
  GZ_HCRC,    /* FHCRC's two bytes */
  GZ_BODY,    /* the deflate body */
  GZ_TRAILER, /* CRC-32 and ISIZE */
} gzip_state;

#define GZ_FHCRC 0x02u
#define GZ_FEXTRA 0x04u
#define GZ_FNAME 0x08u
#define GZ_FCOMMENT 0x10u
/* The flag bits RFC 1952 reserves, which must be zero. */
#define GZ_FRESERVED 0xe0u

/* What one step of a member's decoder ended on. */
enum {
  STEP_ERROR = -1,
  STEP_INPUT, /* consumed everything offered; needs more input */
  STEP_FULL,  /* stopped at the output limit; may have more to give */
  STEP_END,   /* the member ended; unconsumed input follows it */
};

struct bytes {
  unsigned char *p;
  size_t len;
  size_t cap;
};

/* What a stream keeps beside a Wuffs decoder, in one block with the
 * decoder's own struct and then `slice`, CODEC_SLICE bytes, after it
 * ([`decoder_alloc`]). `slice` holds output
 * Wuffs has written but the caller has not been given yet, because it would
 * have gone past the output limit; Wuffs is not run again until it has all
 * gone out. So every call offers Wuffs a whole slice: it asks for room for
 * several bytes at once, and offered fewer it would never move. */
struct decoder {
  wuffs_base__io_transformer *wuffs;
  unsigned char *slice;
  size_t held_ofs;
  size_t held_len;
  int body_done;
  /* xz: the dictionary, which Wuffs asks for once a block names its size. */
  unsigned char *work;
  size_t work_len;
  uint64_t made; /* bytes of the body so far, which Wuffs places a buffer by */
  char why[96]; /* the words of the refusal, where they are Wuffs' own */

  gzip_state gstate;
  unsigned char field[10];
  size_t field_have;
  unsigned flg;
  size_t extra_remaining;
  /* The CRC-32 of the member's header so far, whose low 16 bits FHCRC
   * holds. */
  uint32_t hcrc;
  uint32_t crc;   /* the current gzip member's output CRC-32 */
  uint32_t isize; /* ... and its length, mod 2^32 */
};

struct stream {
  stream_op op;
  stream_format format;
  /* finish() ran, an error did, the stream was closed or collected, or
   * an update/finish is under way (see `begin`): methods now throw. */
  int finished;
  int ended;    /* decoder: the compressed data's end has been seen */
  int more;     /* decoder: the last call stopped at its output limit */

  /* Decoder state. */
  phase ph;
  int members;        /* how many members have ended */
  size_t padding;     /* xz: NUL bytes seen since the last stream ended */
  uint64_t memlimit;  /* xz: the decoder's memory ceiling */
  struct bytes in;    /* input not consumed yet */
  size_t in_pos;
  struct bytes rest;  /* input after the end of the compressed data */
  struct decoder *dec; /* deflate, xz and bzip2 */

  /* zstd, both directions: CODEC_SLICE bytes of output room for one
   * library call, owned from the constructor to `release`. */
  unsigned char *slice;

  ZSTD_DCtx *zd;
  uint64_t zwindow;  /* zstd: the largest window, in bytes, a frame may declare */
  int zhdr_ok;       /* zstd: the current frame's header has been checked */
  int zdrain;        /* zstd: the last step stopped at the output limit, so
                        zstd may hold output it can give with no input */
  unsigned long long zsize; /* zstd: the content size the current frame declares,
                               or ZSTD_CONTENTSIZE_UNKNOWN */
  unsigned long long zmade; /* zstd: the bytes the current frame has decoded to */

  /* Encoder state. */
  tdefl_compressor *tdefl;
  size_t window; /* deflate: how far back a match reaches, at most */
  ZSTD_CCtx *zc;
  int wrote_header;
  uint32_t enc_crc;
  uint32_t enc_isize;
};

/* Where decoded output goes, and how much more of it may go there. */
struct sink {
  luaL_Buffer *b;
  size_t budget;
};

static void sink_add (struct sink *out, const void *p, size_t n) {
  if (n == 0) return;
  luaL_addlstring(out->b, (const char *)p, n);
  out->budget -= n;
}

static int bytes_append (struct bytes *b, const void *data, size_t len) {
  if (len == 0) return 0;
  if (len > SIZE_MAX - b->len) return -1;
  if (b->len + len > b->cap) {
    size_t room = b->cap == 0 ? 256 : b->cap;
    while (room < b->len + len) {
      room = room > SIZE_MAX / 2 ? b->len + len : room * 2;
    }
    unsigned char *grown = cosmic_realloc(b->p, room);
    if (grown == NULL) return -1;
    b->p = grown;
    b->cap = room;
  }
  memcpy(b->p + b->len, data, len);
  b->len += len;
  return 0;
}

static struct stream *checked_stream (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  if (s->finished) {
    luaL_error(L, "compress: the stream is finished"); /* throws: a use after the
                                                end is a bug, not a
                                                runtime failure */
  }
  return s;
}

/* Marks the stream finished for the length of an update or finish. The
 * codec may already have consumed input when a buffer's growth raises
 * on memory, and nothing can say where it stopped, so a raise leaves
 * the stream finished; only a normal return from `update` clears the
 * mark again. */
static void begin (struct stream *s) { s->finished = 1; }

/* A deflate compressor (about 300 KB) and an inflater (about 110 KB), each kept
 * for the next stream to reuse: making one for each small body (a zip
 * writer's or reader's file) cost most of its time in the allocation.
 * One of each is kept; another is freed. Taken and given back
 * atomically, since threads may compress at once. */
static void *spare_tdefl = NULL;
static void *spare_dec = NULL;

/* The spare `slot` holds, or `size` new bytes; NULL on failure. The
 * caller sets it up whole (tdefl_init, [`start_decoder`]). */
static void *take_spare (void **slot, size_t size) {
#ifdef COSMIC_CHECKED
  /* The checked core keeps no spare: its heap counts each stream's block
   * live and freed with the stream, and refuses it under
   * testing.fail_allocations (core/allocation_test.tl). */
  (void)slot;
  return cosmic_malloc(size);
#else
  void *p = __atomic_exchange_n(slot, NULL, __ATOMIC_ACQ_REL);
  return p != NULL ? p : cosmic_malloc(size);
#endif
}

/* Keeps `p` as `slot`'s spare, freeing the one it replaces. */
static void give_spare (void **slot, void *p) {
  if (p == NULL) return;
#ifdef COSMIC_CHECKED
  (void)slot;
  cosmic_free(p);
#else
  cosmic_free(__atomic_exchange_n(slot, p, __ATOMIC_ACQ_REL));
#endif
}

static tdefl_compressor *take_tdefl (void) {
  return take_spare(&spare_tdefl, sizeof(tdefl_compressor));
}

static void give_tdefl (tdefl_compressor *d) { give_spare(&spare_tdefl, d); }

/* Frees the codec's own state; `rest` stays for the caller to read. */
static void release (struct stream *s) {
  give_tdefl(s->tdefl);
  s->tdefl = NULL;
  if (s->dec != NULL) {
    cosmic_free(s->dec->work);
    if (s->op == OP_INFLATE) {
      give_spare(&spare_dec, s->dec);
    } else {
      cosmic_free(s->dec);
    }
    s->dec = NULL;
  }
  cosmic_free(s->slice);
  s->slice = NULL;
  ZSTD_freeDCtx(s->zd);
  s->zd = NULL;
  ZSTD_freeCCtx(s->zc);
  s->zc = NULL;
  cosmic_free(s->in.p);
  memset(&s->in, 0, sizeof s->in);
  s->in_pos = 0;
  s->more = 0;
}

/* Drops the partial output in `out`, finishes the stream, and returns
 * nil and a Failure of "compress: " and `msg` -- the shape of every decoder failure. Never inlined, so
 * the tests that reach a failure enter this one copy. */
__attribute__((noinline)) static int fail (lua_State *L, struct stream *s, luaL_Buffer *out,
                 const char *msg) {
  luaL_pushresult(out);
  lua_pop(L, 1);
  s->finished = 1;
  s->more = 0;
  /* `msg` may be the decoder's own `why`: copied before it is freed. */
  lua_pushfstring(L, "compress: %s", msg);
  release(s);
  return cosmic_failure_from_top(L);
}

/* ---- Wuffs: raw deflate, zlib, the gzip body, xz and bzip2 ---- */

/* The CRC-32 of `p[0..n)` after bytes whose CRC-32 is `crc`. Wuffs' hasher
 * starts from nothing alone, so for a `crc` other than nothing's, 0, it is
 * first given the one four-byte word that brings it there: the word a
 * CRC-32 register run backwards for 32 bits stands at. */
static uint32_t crc32_add (uint32_t crc, const void *p, size_t n) {
  _Alignas(16) unsigned char room[64];
  wuffs_crc32__ieee_hasher *hasher = (wuffs_crc32__ieee_hasher *)(void *)room;
  if (sizeof__wuffs_crc32__ieee_hasher() > sizeof room) abort();
  wuffs_base__status started = wuffs_crc32__ieee_hasher__initialize(
      hasher, sizeof__wuffs_crc32__ieee_hasher(), WUFFS_VERSION, 0);
  if (started.repr != NULL) abort();
  if (crc != 0) {
    uint32_t reg = ~crc;
    for (int bit = 0; bit < 32; bit++) {
      reg = reg >> 31 != 0 ? (reg ^ 0xedb88320u) << 1 | 1u : reg << 1;
    }
    unsigned char word[4];
    cosmic_store_le32(word, ~reg);
    wuffs_crc32__ieee_hasher__update(hasher, wuffs_base__make_slice_u8(word, sizeof word));
  }
  return wuffs_crc32__ieee_hasher__update_u32(
      hasher, wuffs_base__make_slice_u8((uint8_t *)p, n));
}

/* Starts `s`'s decoder on a new member. The struct's arrays stay as the
 * last member left them: clearing bzip2's 4 MB for each of many empty
 * members would cost far more than reading them. */
static void start_decoder (struct stream *s) {
  struct decoder *d = s->dec;
  void *codec = d->wuffs;
  uint32_t flags = WUFFS_INITIALIZE__LEAVE_INTERNAL_BUFFERS_UNINITIALIZED;
  wuffs_base__status status;
  if (s->op == OP_XZ) {
    status = wuffs_xz__decoder__initialize(codec, sizeof__wuffs_xz__decoder(), WUFFS_VERSION, flags);
  } else if (s->op == OP_BZ2) {
    status = wuffs_bzip2__decoder__initialize(codec, sizeof__wuffs_bzip2__decoder(), WUFFS_VERSION, flags);
  } else if (s->format == FMT_ZLIB) {
    status = wuffs_zlib__decoder__initialize(codec, sizeof__wuffs_zlib__decoder(), WUFFS_VERSION, flags);
  } else {
    /* The gzip body is plain deflate: its framing is parsed here. */
    status = wuffs_deflate__decoder__initialize(codec, sizeof__wuffs_deflate__decoder(), WUFFS_VERSION, flags);
  }
  /* It refuses a wrong size, version or flag, which none of these is. */
  if (status.repr != NULL) abort();
  d->body_done = 0;
  d->made = 0;
  d->crc = 0;
  d->isize = 0;
}

/* `size` rounded up to a multiple of 16, the most a field can want. */
static size_t whole16 (size_t size) { return (size + 15) & ~(size_t)15; }

/* Gives `s` its decoder, all zero but `slice`: a spare holds what another
 * stream decoded. Returns -1 when memory runs out. */
static int decoder_alloc (struct stream *s) {
  /* One size for the three formats that share the spare: zlib's decoder
   * holds a deflate one. */
  size_t size = s->op == OP_XZ    ? sizeof__wuffs_xz__decoder()
                : s->op == OP_BZ2 ? sizeof__wuffs_bzip2__decoder()
                                  : sizeof__wuffs_zlib__decoder();
  size_t offset = whole16(sizeof(struct decoder));
  size_t zeroed = offset + whole16(size);
  unsigned char *block;
  if (s->op == OP_INFLATE) {
    block = take_spare(&spare_dec, zeroed + CODEC_SLICE);
    if (block != NULL) memset(block, 0, zeroed);
  } else {
    /* bzip2's pages stay untouched until a block needs them. */
    block = cosmic_calloc(1, zeroed + CODEC_SLICE);
  }
  if (block == NULL) return -1;
  s->dec = (struct decoder *)(void *)block;
  s->dec->wuffs = (wuffs_base__io_transformer *)(void *)(block + offset);
  s->dec->slice = block + zeroed;
  return 0;
}

/* Gives the xz decoder the dictionary it asked for. A block's dictionary
 * starts empty, so nothing of the last one is kept. */
static const char *grow_work (struct stream *s) {
  struct decoder *d = s->dec;
  uint64_t need = wuffs_base__io_transformer__workbuf_len(d->wuffs).min_incl;
  if (need > s->memlimit) return "xz memory limit exceeded";
  cosmic_free(d->work);
  d->work_len = 0;
  d->work = cosmic_malloc((size_t)need);
  if (d->work == NULL) return "out of memory";
  d->work_len = (size_t)need;
  return NULL;
}

/* What Wuffs refused, in its own words ("#deflate: bad distance") after
 * this format's name. Data that is whole but asks for what Wuffs has not is
 * not corrupt: an "unsupported" filter, or the preset dictionary a zlib
 * stream wants, which is a note ("@zlib: dictionary required"). */
static const char *refusal (struct stream *s, wuffs_base__status status) {
  const char *colon = strstr(status.repr, ": ");
  const char *words = colon == NULL ? status.repr : colon + 2;
  const char *kind = s->op == OP_XZ ? "xz" : s->op == OP_BZ2 ? "bzip2" : "compressed";
  bool whole = status.repr[0] == '@' || strncmp(words, "unsupported", 11) == 0;
  snprintf(s->dec->why, sizeof s->dec->why, "%s %s data (%s)",
           whole ? "cannot read" : "corrupt", kind, words);
  return s->dec->why;
}

static int wuffs_step (struct stream *s, const unsigned char *p, size_t n,
                       size_t *used, struct sink *out, const char **err) {
  struct decoder *d = s->dec;
  size_t i = 0;
  int starved = 0;
  for (;;) {
    if (d->held_len > 0) {
      size_t k = d->held_len < out->budget ? d->held_len : out->budget;
      sink_add(out, d->slice + d->held_ofs, k);
      d->held_ofs += k;
      d->held_len -= k;
      if (d->held_len > 0) {
        *used = i;
        return STEP_FULL;
      }
    }
    if (d->body_done) {
      *used = i;
      return STEP_END;
    }
    if (starved) {
      *used = i;
      return STEP_INPUT;
    }
    wuffs_base__io_buffer src = wuffs_base__ptr_u8__reader((uint8_t *)(p + i), n - i, false);
    wuffs_base__io_buffer dst = wuffs_base__ptr_u8__writer(d->slice, CODEC_SLICE);
    dst.meta.pos = d->made;
    wuffs_base__status status = wuffs_base__io_transformer__transform_io(
        d->wuffs, &dst, &src, wuffs_base__make_slice_u8(d->work, d->work_len));
    i += src.meta.ri;
    d->held_ofs = 0;
    d->held_len = dst.meta.wi;
    d->made += dst.meta.wi;
    if (s->format == FMT_GZIP) {
      d->crc = crc32_add(d->crc, d->slice, d->held_len);
      d->isize += (uint32_t)d->held_len;
    }
    if (status.repr == NULL) {
      d->body_done = 1;
    } else if (status.repr == wuffs_base__suspension__short_read) {
      starved = 1; /* Wuffs takes every byte offered before asking */
    } else if (status.repr == wuffs_base__suspension__short_workbuf) {
      *err = grow_work(s);
      if (*err != NULL) return STEP_ERROR;
    } else if (status.repr != wuffs_base__suspension__short_write || d->held_len == 0) {
      /* A zlib stream that wants a dictionary ends here too. */
      *err = refusal(s, status);
      return STEP_ERROR;
    }
  }
}

/* Copies bytes toward a fixed-size header field; true once it holds
 * `need` of them. */
static int gzip_collect (struct decoder *f, const unsigned char *p,
                         size_t n, size_t *i, size_t need) {
  while (*i < n && f->field_have < need) f->field[f->field_have++] = p[(*i)++];
  return f->field_have == need;
}

/* Moves to whichever optional header part the flags still name, or to
 * the body once none is left. Each part clears its flag when done. */
static void gzip_next (struct stream *s) {
  struct decoder *f = s->dec;
  f->field_have = 0;
  if (f->flg & GZ_FEXTRA) {
    f->gstate = GZ_XLEN;
  } else if (f->flg & GZ_FNAME) {
    f->gstate = GZ_NAME;
  } else if (f->flg & GZ_FCOMMENT) {
    f->gstate = GZ_COMMENT;
  } else if (f->flg & GZ_FHCRC) {
    f->gstate = GZ_HCRC;
  } else {
    f->gstate = GZ_BODY;
    start_decoder(s);
  }
}

static int gzip_step (struct stream *s, const unsigned char *p, size_t n,
                      size_t *used, struct sink *out, const char **err) {
  struct decoder *f = s->dec;
  size_t i = 0;
  for (;;) {
    switch (f->gstate) {
      case GZ_FIXED: {
        size_t from = i;
        bool whole = gzip_collect(f, p, n, &i, 10);
        f->hcrc = crc32_add(f->hcrc, p + from, i - from);
        if (!whole) goto starved;
        if (f->field[2] != 8) {
          *err = "unsupported gzip compression method";
          return STEP_ERROR;
        }
        if (f->field[3] & GZ_FRESERVED) {
          *err = "gzip header sets reserved flags";
          return STEP_ERROR;
        }
        f->flg = f->field[3];
        gzip_next(s);
        break;
      }
      case GZ_XLEN: {
        size_t from = i;
        bool whole = gzip_collect(f, p, n, &i, 2);
        f->hcrc = crc32_add(f->hcrc, p + from, i - from);
        if (!whole) goto starved;
        f->extra_remaining = (size_t)f->field[0] | ((size_t)f->field[1] << 8);
        f->gstate = GZ_EXTRA;
        break;
      }
      case GZ_EXTRA: {
        size_t take = n - i < f->extra_remaining ? n - i : f->extra_remaining;
        f->hcrc = crc32_add(f->hcrc, p + i, take);
        i += take;
        f->extra_remaining -= take;
        if (f->extra_remaining > 0) goto starved;
        f->flg &= ~GZ_FEXTRA;
        gzip_next(s);
        break;
      }
      case GZ_NAME:
      case GZ_COMMENT: {
        const unsigned char *nul = i < n ? memchr(p + i, 0, n - i) : NULL;
        size_t end = nul == NULL ? n : (size_t)(nul - p) + 1;
        f->hcrc = crc32_add(f->hcrc, p + i, end - i);
        i = end;
        if (nul == NULL) goto starved;
        f->flg &= f->gstate == GZ_NAME ? ~GZ_FNAME : ~GZ_FCOMMENT;
        gzip_next(s);
        break;
      }
      case GZ_HCRC:
      if (!gzip_collect(f, p, n, &i, 2)) goto starved;
      if (((uint32_t)f->field[0] | (uint32_t)f->field[1] << 8) != (f->hcrc & 0xffffu)) {
        *err = "gzip header CRC mismatch";
        return STEP_ERROR;
      }
      f->flg &= ~GZ_FHCRC;
      gzip_next(s);
      break;
      case GZ_BODY: {
        size_t u = 0;
        int rc = wuffs_step(s, p + i, n - i, &u, out, err);
        i += u;
        if (rc != STEP_END) {
          *used = i;
          return rc;
        }
        f->field_have = 0;
        f->gstate = GZ_TRAILER;
        break;
      }
      case GZ_TRAILER:
      if (!gzip_collect(f, p, n, &i, 8)) goto starved;
      if (cosmic_load_le32(f->field) != f->crc) {
        *err = "gzip CRC-32 mismatch";
        return STEP_ERROR;
      }
      if (cosmic_load_le32(f->field + 4) != f->isize) {
        *err = "gzip size mismatch";
        return STEP_ERROR;
      }
      *used = i;
      return STEP_END;
    }
  }
  starved:
  *used = i;
  return STEP_INPUT;
}

/* ---- zstd ---- */

/* zstd's allocator: the core's own, so the checked core counts and
 * refuses what zstd allocates as it does the rest of this file's. */
static void *zstd_alloc (void *opaque, size_t size) {
  (void)opaque;
  return cosmic_malloc(size);
}

static void zstd_free (void *opaque, void *block) {
  (void)opaque;
  cosmic_free(block);
}

static const ZSTD_customMem zstd_memory = {zstd_alloc, zstd_free, NULL};

/* What a zstd failure says, for one of the decoder's codes. */
static const char *zstd_why (size_t rc) {
  switch (ZSTD_getErrorCode(rc)) {
    case ZSTD_error_memory_allocation:
    return "out of memory";
    case ZSTD_error_frameParameter_windowTooLarge:
    return "zstd window larger than the limit";
    default:
    return "corrupt zstd data";
  }
}

/* One frame, regular or skippable: ZSTD_decompressStream returns 0 at
 * the end of each, and is ready for the next without a reset. */
static int zstd_step (struct stream *s, const unsigned char *p, size_t n,
                      size_t *used, struct sink *out, const char **err) {
  size_t i = 0;
  /* zstd counts a call that is given nothing and holds nothing as a
   * failure to progress, and gives up after sixteen. */
  if (n == 0 && !s->zdrain) {
    *used = 0;
    return STEP_INPUT;
  }
  /* zstd decodes a frame whole, before it looks at the window it
   * declares, when the frame's header gives a content size that fits
   * and every byte is in hand; so the window is judged here, from the
   * header, whatever the input's split. A header cut short is left
   * unconsumed to be offered again with more. */
  if (!s->zhdr_ok) {
    ZSTD_frameHeader h;
    size_t need = ZSTD_getFrameHeader(&h, p, n);
    if (ZSTD_isError(need)) {
      *err = zstd_why(need);
      return STEP_ERROR;
    }
    if (need > 0) {
      *used = 0;
      return STEP_INPUT;
    }
    if (h.frameType == ZSTD_frame && h.windowSize > s->zwindow) {
      *err = "zstd window larger than the limit";
      return STEP_ERROR;
    }
    s->zsize = h.frameType == ZSTD_frame ? h.frameContentSize : ZSTD_CONTENTSIZE_UNKNOWN;
    s->zmade = 0;
    s->zhdr_ok = 1;
  }
  s->zdrain = 0;
  for (;;) {
    if (out->budget == 0) {
      s->zdrain = 1;
      *used = i;
      return STEP_FULL;
    }
    size_t out_take = out->budget < CODEC_SLICE ? out->budget : CODEC_SLICE;
    ZSTD_outBuffer o = {s->slice, out_take, 0};
    ZSTD_inBuffer in = {p + i, n - i, 0};
    size_t rc = ZSTD_decompressStream(s->zd, &o, &in);
    i += in.pos;
    sink_add(out, s->slice, o.pos);
    s->zmade += o.pos;
    if (ZSTD_isError(rc)) {
      *err = zstd_why(rc);
      return STEP_ERROR;
    }
    if (rc == 0) {
      /* RFC 8878 makes a declared content size the frame's size. zstd
       * checks it itself only when it decodes the frame whole or ends it
       * on a block that holds data, so a frame that ends on an empty last
       * block would pass or fail by how its input was split. */
      if (s->zsize != ZSTD_CONTENTSIZE_UNKNOWN && s->zmade != s->zsize) {
        *err = "corrupt zstd data";
        return STEP_ERROR;
      }
      *used = i;
      return STEP_END;
    }
    /* Output short of the room it had means zstd flushed all it holds,
     * so with the input gone it waits for more. */
    if (i == n && o.pos < out_take) {
      *used = i;
      return STEP_INPUT;
    }
  }
}

/* ---- members ---- */

/* Whether `p[0..n)` begins a zstd frame or a skippable frame
 * (0x184D2A50 to 0x184D2A5F, little-endian), as magic_match returns. */
static int zstd_magic (const unsigned char *p, size_t n) {
  static const unsigned char frame[] = {0x28, 0xb5, 0x2f, 0xfd};
  static const unsigned char skippable[] = {0x50, 0x2a, 0x4d, 0x18};
  int frame_ok = 1;
  int skip_ok = 1;
  for (size_t k = 0; k < 4; k++) {
    if (k == n) return frame_ok || skip_ok ? -1 : 0;
    frame_ok = frame_ok && p[k] == frame[k];
    skip_ok = skip_ok && (k == 0 ? (p[k] & 0xf0) == skippable[k]
                                 : p[k] == skippable[k]);
  }
  return frame_ok || skip_ok;
}

/* Whether `p[0..n)` begins the next member: 1 when it does, 0 when it
 * cannot, -1 when too few bytes have arrived to tell. */
static int magic_match (const struct stream *s, const unsigned char *p,
                        size_t n) {
  if (s->op == OP_ZSTD) return zstd_magic(p, n);
  static const unsigned char gz[] = {0x1f, 0x8b};
  static const unsigned char bz[] = {'B', 'Z', 'h', 0};
  static const unsigned char xz[] = {0xfd, '7', 'z', 'X', 'Z', 0};
  const unsigned char *magic =
      s->op == OP_BZ2 ? bz : s->op == OP_XZ ? xz : gz;
  size_t need = s->op == OP_BZ2 ? 4 : s->op == OP_XZ ? 6 : 2;
  for (size_t k = 0; k < need; k++) {
    if (k == n) return -1;
    if (s->op == OP_BZ2 && k == 3) {
      if (p[k] < '1' || p[k] > '9') return 0;
    } else if (p[k] != magic[k]) {
      return 0;
    }
  }
  return 1;
}

static void start_member (struct stream *s) {
  if (s->op == OP_INFLATE) {
    s->dec->gstate = GZ_FIXED;
    s->dec->field_have = 0;
    s->dec->hcrc = 0;
    return;
  }
  if (s->op == OP_ZSTD) { /* the context starts each frame afresh */
    s->zhdr_ok = 0;
    return;
  }
  /* One stream at a time: stream padding and what follows the last stream
   * are this file's to judge, the same way gzip members are. */
  start_decoder(s);
}

static int member_step (struct stream *s, const unsigned char *p, size_t n,
                        size_t *used, struct sink *out, const char **err) {
  if (s->op == OP_ZSTD) return zstd_step(s, p, n, used, out, err);
  if (s->format == FMT_GZIP) return gzip_step(s, p, n, used, out, err);
  return wuffs_step(s, p, n, used, out, err);
}

static const char *not_a_stream (const struct stream *s) {
  return s->op == OP_BZ2    ? "not a bzip2 stream"
         : s->op == OP_XZ   ? "not an xz stream"
         : s->op == OP_ZSTD ? "not a zstd stream"
                            : "not a gzip stream";
}

static const char *truncated (const struct stream *s) {
  if (s->op == OP_BZ2) return "truncated bzip2 stream";
  if (s->op == OP_XZ) return "truncated xz stream";
  if (s->op == OP_ZSTD) return "truncated zstd stream";
  if (s->format == FMT_GZIP) return "truncated gzip stream";
  return "truncated compressed stream";
}

/* Ends the last member. xz stream padding is a whole number of
 * four-byte words; NUL bytes that fall short of that are not padding,
 * so they become the first bytes of `rest`. */
static int enter_trailing (struct stream *s) {
  static const unsigned char zeros[4] = {0};
  if (s->padding % 4 != 0) {
    for (size_t k = 0; k < s->padding; k += 4) {
      size_t take = s->padding - k < 4 ? s->padding - k : 4;
      if (bytes_append(&s->rest, zeros, take) != 0) return -1;
    }
  }
  s->padding = 0;
  s->ph = PH_TRAILING;
  s->ended = 1;
  return 0;
}

/* Decodes `p[0..n)`, sets `*used` to how much of it was taken, and
 * leaves the rest for the caller to offer again. Stops early, setting
 * `s->more`, when the sink's budget runs out. `at_end` says no input
 * follows, so bytes that might yet have begun a further member are
 * judged now as trailing bytes. Returns -1 with `*err` on failure. */
static int decode (struct stream *s, const unsigned char *p, size_t n,
                   int at_end, struct sink *out, size_t *used,
                   const char **err) {
  size_t i = 0;
  s->more = 0;
  for (;;) {
    if (s->ph == PH_TRAILING) {
      if (bytes_append(&s->rest, p + i, n - i) != 0) goto oom;
      *used = n;
      return 0;
    }
    if (s->ph == PH_MEMBER) {
      size_t u = 0;
      int rc = member_step(s, p + i, n - i, &u, out, err);
      i += u;
      if (rc == STEP_ERROR) return -1;
      if (rc == STEP_END) {
        s->members++;
        if (s->op == OP_INFLATE && s->format != FMT_GZIP) {
          if (enter_trailing(s) != 0) goto oom;
        } else {
          s->ph = PH_BETWEEN;
        }
        continue;
      }
      if (rc == STEP_FULL) s->more = 1;
      *used = i;
      return 0;
    }
    /* PH_BETWEEN */
    if (i == n) {
      *used = i;
      return 0;
    }
    if (s->op == OP_XZ && s->members > 0 && p[i] == 0) {
      s->padding++;
      i++;
      continue;
    }
    int m = magic_match(s, p + i, n - i);
    if (m < 0 && !at_end) {
      *used = i; /* kept, and judged again once more has arrived */
      return 0;
    }
    if (m <= 0) {
      if (s->members == 0) {
        *err = m < 0 ? truncated(s) : not_a_stream(s);
        return -1;
      }
      if (enter_trailing(s) != 0) goto oom;
      continue;
    }
    if (s->padding % 4 != 0) {
      *err = "corrupt xz stream padding";
      return -1;
    }
    s->padding = 0;
    start_member(s);
    s->ph = PH_MEMBER;
  }
  oom:
  *err = "out of memory";
  return -1;
}

/* ---- constructors ---- */

static const char *const format_names[] = {"raw", "zlib", "gzip", NULL};

static struct stream *new_stream (lua_State *L, stream_op op) {
  struct stream *s = lua_newuserdatauv(L, sizeof *s, 0);
  memset(s, 0, sizeof *s);
  luaL_setmetatable(L, STREAM_TYPE);
  s->op = op;
  return s;
}

static int inflater (lua_State *L) {
  stream_format fmt =
      (stream_format)luaL_checkoption(L, 1, NULL, format_names);
  struct stream *s = new_stream(L, OP_INFLATE);
  s->format = fmt;
  if (decoder_alloc(s) != 0) {
    return cosmic_failure(L, "compress: out of memory");
  }
  if (fmt == FMT_GZIP) {
    s->ph = PH_BETWEEN;
  } else {
    s->ph = PH_MEMBER;
    start_decoder(s);
  }
  return 1;
}

static int deflater (lua_State *L) {
  stream_format fmt =
      (stream_format)luaL_checkoption(L, 1, NULL, format_names);
  lua_Integer level = luaL_optinteger(L, 2, MZ_DEFAULT_LEVEL);
  luaL_argcheck(L, level >= 0 && level <= 10, 2, "level must be 0 to 10");
  lua_Integer bits = luaL_optinteger(L, 3, 15);
  luaL_argcheck(L, bits >= 9 && bits <= 15, 3, "window_bits must be 9 to 15");
  struct stream *s = new_stream(L, OP_DEFLATE);
  s->format = fmt;
  s->window = (size_t)1 << bits;
  s->tdefl = take_tdefl();
  if (s->tdefl == NULL) {
    return cosmic_failure(L, "compress: out of memory");
  }
  /* Raw deflate for gzip too: its header and trailer are written by
   * hand, around a plain deflate body. */
  int window_bits = fmt == FMT_ZLIB ? 15 : -15;
  mz_uint flags = tdefl_create_comp_flags_from_zip_params(
      (int)level, window_bits, MZ_DEFAULT_STRATEGY);
  tdefl_init(s->tdefl, NULL, NULL, (int)flags);
  return 1;
}

/* Gives `s` its output scratch; on failure ends it and pushes what the
 * constructor returns. */
static int slice_alloc (lua_State *L, struct stream *s) {
  s->slice = cosmic_malloc(CODEC_SLICE);
  if (s->slice != NULL) return 0;
  s->finished = 1;
  release(s);
  return cosmic_failure(L, "compress: out of memory");
}

static int xz_decoder (lua_State *L) {
  lua_Integer memlimit = luaL_optinteger(L, 1, DEFAULT_XZ_MEMLIMIT);
  luaL_argcheck(L, memlimit > 0, 1, "the memory limit must be positive");
  struct stream *s = new_stream(L, OP_XZ);
  if (decoder_alloc(s) != 0) return cosmic_failure(L, "compress: out of memory");
  s->memlimit = (uint64_t)memlimit;
  s->ph = PH_BETWEEN;
  return 1;
}

static int bz2_decoder (lua_State *L) {
  struct stream *s = new_stream(L, OP_BZ2);
  if (decoder_alloc(s) != 0) return cosmic_failure(L, "compress: out of memory");
  s->ph = PH_BETWEEN;
  return 1;
}

/* The smallest window log whose window holds `max_window` bytes (or
 * zstd's largest), so zstd's own limit, a backstop to the header check
 * in [`zstd_step`], never refuses a window that check allows. */
static int window_log (lua_Integer max_window) {
  int log = ZSTD_WINDOWLOG_MIN;
  while (log < ZSTD_WINDOWLOG_MAX && ((lua_Integer)1 << log) < max_window) {
    log++;
  }
  return log;
}

static int zstd_decoder (lua_State *L) {
  lua_Integer max_window = luaL_optinteger(L, 1, DEFAULT_ZSTD_WINDOW);
  luaL_argcheck(L, max_window >= ((lua_Integer)1 << ZSTD_WINDOWLOG_MIN), 1,
                "the window limit must be at least 1024");
  struct stream *s = new_stream(L, OP_ZSTD);
  if (slice_alloc(L, s) != 0) return 2;
  s->ph = PH_BETWEEN;
  s->zwindow = (uint64_t)max_window;
  s->zd = ZSTD_createDCtx_advanced(zstd_memory);
  if (s->zd == NULL) {
    s->finished = 1;
    release(s);
    return cosmic_failure(L, "compress: out of memory");
  }
  /* Cannot fail: window_log stays within the parameter's bounds. */
  (void)ZSTD_DCtx_setParameter(s->zd, ZSTD_d_windowLogMax,
                               window_log(max_window));
  return 1;
}

static int zstd_encoder (lua_State *L) {
  int level = cosmic_optint(L, 1, DEFAULT_ZSTD_LEVEL);
  luaL_argcheck(L, level >= 1 && level <= MAX_ZSTD_LEVEL, 1,
                "level must be 1 to 19");
  int pledged = !lua_isnoneornil(L, 2);
  lua_Integer size = pledged ? luaL_checkinteger(L, 2) : 0;
  luaL_argcheck(L, size >= 0, 2, "size must not be negative");
  struct stream *s = new_stream(L, OP_ZSTD_ENCODE);
  if (slice_alloc(L, s) != 0) return 2;
  s->zc = ZSTD_createCCtx_advanced(zstd_memory);
  /* A checksum on every frame, as the `zstd` command writes one. */
  if (s->zc == NULL ||
      ZSTD_isError(ZSTD_CCtx_setParameter(s->zc, ZSTD_c_compressionLevel,
                                          level)) ||
      ZSTD_isError(ZSTD_CCtx_setParameter(s->zc, ZSTD_c_checksumFlag, 1)) ||
      /* A frame that names its size and keeps its window within the
       * limit core/unzstd.c holds it to; the encoder then refuses input
       * of another size. */
      (pledged &&
       (ZSTD_isError(ZSTD_CCtx_setPledgedSrcSize(s->zc, (unsigned long long)size)) ||
        ZSTD_isError(ZSTD_CCtx_setParameter(s->zc, ZSTD_c_windowLog,
                                            COSMIC_UNZSTD_WINDOW_LOG))))) {
    s->finished = 1;
    release(s);
    return cosmic_failure(L, "compress: out of memory");
  }
  return 1;
}

/* ---- encoder ---- */

/* Holds the matches of the next tdefl_compress of `s`, given at most
 * `len` bytes, to `s`'s window, and returns how many of them to give it.
 * miniz's own window is fixed at 32 KiB, but a match reaches no further
 * back than `m_dict_size`, which grows by one for each byte a call codes:
 * the bytes it is given, and those looked ahead at before, fewer than
 * TDEFL_MAX_MATCH_LEN. A flush is given no bytes, and codes only those
 * looked ahead at, so it needs no hold of its own. (miniz's faster path
 * for level 1 looks 4096 bytes ahead; miniz.h compiles it out.) */
static size_t hold_window (struct stream *s, size_t len) {
  if (s->window == TDEFL_LZ_DICT_SIZE) return len;
  size_t piece = s->window / 8;
  mz_uint reach = (mz_uint)(s->window - piece - TDEFL_MAX_MATCH_LEN);
  if (s->tdefl->m_dict_size > reach) s->tdefl->m_dict_size = reach;
  return len < piece ? len : piece;
}

/* Compresses `data` (which may be empty, to flush) with `flush`,
 * appending to `out`: every byte is taken, and with TDEFL_FINISH the
 * stream is closed. Returns NULL, or why it failed. */
static const char *deflate_chunk (struct stream *s, const unsigned char *data,
                                  size_t len, tdefl_flush flush,
                                  luaL_Buffer *out) {
  unsigned char buffer[8192];
  size_t in_pos = 0;
  for (;;) {
    size_t in_size = hold_window(s, len - in_pos);
    size_t out_size = sizeof buffer;
    /* A fault takes the encoder away, which miniz answers as a call it
     * cannot take. */
    tdefl_compressor *encoder = COSMIC_FAULT("tdefl_compress") ? NULL : s->tdefl;
    tdefl_status status = tdefl_compress(encoder, data + in_pos, &in_size,
                                         buffer, &out_size, flush);
    in_pos += in_size;
    luaL_addlstring(out, (const char *)buffer, out_size);
    if (status == TDEFL_STATUS_DONE) return NULL;
    /* A call miniz cannot take: it wrote nothing, so the stream has no
     * end. */
    if (status != TDEFL_STATUS_OKAY) return "the deflate encoder failed";
    /* Under TDEFL_FINISH, OKAY means more to come even with room left:
     * a block of buffered codes can be flushed as the lookahead drains,
     * and the call that gives out its last bytes comes before the final
     * block, so only DONE ends the stream. */
    if (flush != TDEFL_FINISH && in_pos >= len && out_size < sizeof buffer) return NULL;
  }
}

/* Compresses `data` with `mode`, appending to `out`: every byte is
 * taken, and with ZSTD_e_end the frame is closed. Returns NULL, or why
 * it failed. */
static const char *zstd_chunk (struct stream *s, const unsigned char *data,
                               size_t len, ZSTD_EndDirective mode,
                               luaL_Buffer *out) {
  ZSTD_inBuffer in = {data, len, 0};
  for (;;) {
    ZSTD_outBuffer o = {s->slice, CODEC_SLICE, 0};
    size_t rc = ZSTD_compressStream2(s->zc, &o, &in, mode);
    luaL_addlstring(out, (const char *)s->slice, o.pos);
    if (ZSTD_isError(rc)) {
      return ZSTD_getErrorCode(rc) == ZSTD_error_memory_allocation
                 ? "out of memory"
                 : ZSTD_getErrorName(rc);
    }
    /* ZSTD_e_continue is done once the input is taken and the output
     * had room to spare; ZSTD_e_end once nothing is left to flush. */
    if (mode == ZSTD_e_end ? rc == 0 : in.pos == in.size && o.pos < o.size) {
      return NULL;
    }
  }
}

static void gzip_write_header (struct stream *s, luaL_Buffer *out) {
  static const unsigned char header[10] = {
    0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255,
  };
  if (s->format != FMT_GZIP || s->wrote_header) return;
  luaL_addlstring(out, (const char *)header, sizeof header);
  s->wrote_header = 1;
}

static void push_u32le (luaL_Buffer *out, uint32_t v) {
  unsigned char b[4] = {(unsigned char)(v), (unsigned char)(v >> 8),
    (unsigned char)(v >> 16), (unsigned char)(v >> 24)};
  luaL_addlstring(out, (const char *)b, 4);
}

/* ---- methods ---- */

static int stream_update (lua_State *L) {
  struct stream *s = checked_stream(L);
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 2, &len);
  lua_Integer max = luaL_optinteger(L, 3, DEFAULT_MAX_OUT);
  luaL_argcheck(L, max > 0, 3, "the output limit must be positive");
  begin(s);
  luaL_Buffer out;
  luaL_buffinit(L, &out);

  if (s->op == OP_DEFLATE) {
    gzip_write_header(s, &out);
    s->enc_crc = crc32_add(s->enc_crc, data, len);
    s->enc_isize += (uint32_t)len;
    const char *why = deflate_chunk(s, data, len, TDEFL_NO_FLUSH, &out);
    if (why != NULL) return fail(L, s, &out, why);
    luaL_pushresult(&out);
    s->finished = 0;
    return 1;
  }
  if (s->op == OP_ZSTD_ENCODE) {
    const char *why = zstd_chunk(s, data, len, ZSTD_e_continue, &out);
    if (why != NULL) return fail(L, s, &out, why);
    luaL_pushresult(&out);
    s->finished = 0;
    return 1;
  }

  /* With input already waiting, the new chunk joins it; otherwise the
   * chunk is decoded in place and only what is left of it is kept. */
  int backlog = s->in.len > s->in_pos;
  if (backlog && bytes_append(&s->in, data, len) != 0) {
    return fail(L, s, &out, "out of memory");
  }
  const unsigned char *p = backlog ? s->in.p + s->in_pos : data;
  size_t n = backlog ? s->in.len - s->in_pos : len;
  struct sink sink = {&out, (size_t)max};
  size_t used = 0;
  const char *err = NULL;
  if (decode(s, p, n, 0, &sink, &used, &err) != 0) {
    return fail(L, s, &out, err);
  }
  if (backlog) {
    s->in_pos += used;
    if (s->in_pos == s->in.len) {
      s->in.len = s->in_pos = 0;
    } else if (s->in_pos > s->in.len / 2) {
      memmove(s->in.p, s->in.p + s->in_pos, s->in.len - s->in_pos);
      s->in.len -= s->in_pos;
      s->in_pos = 0;
    }
  } else if (used < n) {
    s->in.len = s->in_pos = 0;
    if (bytes_append(&s->in, data + used, n - used) != 0) {
      return fail(L, s, &out, "out of memory");
    }
  }
  luaL_pushresult(&out);
  s->finished = 0;
  return 1;
}

/* Refuses to finish while a decoder holds output back, so `finish`
 * never returns a decoder's bulk. Once that is drained, all that can be
 * left is a partial magic, which goes to `rest`. */
static int stream_finish (lua_State *L) {
  struct stream *s = checked_stream(L);
  if (s->more) {
    return luaL_error(L, "compress: the stream has pending output: drain it with "
                         "update(\"\") while pending() before finish");
  }
  begin(s);
  luaL_Buffer out;
  luaL_buffinit(L, &out);

  if (s->op == OP_DEFLATE) {
    gzip_write_header(s, &out);
    /* An empty string, not NULL: deflate_chunk adds its offset to it. */
    const char *why =
        deflate_chunk(s, (const unsigned char *)"", 0, TDEFL_FINISH, &out);
    if (why != NULL) return fail(L, s, &out, why);
    if (s->format == FMT_GZIP) {
      push_u32le(&out, s->enc_crc);
      push_u32le(&out, s->enc_isize);
    }
    release(s);
    luaL_pushresult(&out);
    return 1;
  }
  if (s->op == OP_ZSTD_ENCODE) {
    /* An empty string, not NULL, as for deflate_chunk above. */
    const char *why =
        zstd_chunk(s, (const unsigned char *)"", 0, ZSTD_e_end, &out);
    if (why != NULL) return fail(L, s, &out, why);
    release(s);
    luaL_pushresult(&out);
    return 1;
  }

  struct sink sink = {&out, SIZE_MAX};
  size_t used = 0;
  const char *err = NULL;
  if (decode(s, s->in.p + s->in_pos, s->in.len - s->in_pos, 1, &sink, &used,
             &err) != 0) {
    return fail(L, s, &out, err);
  }
  if (s->ph == PH_MEMBER) return fail(L, s, &out, truncated(s));
  if (s->ph == PH_BETWEEN) {
    if (s->members == 0) return fail(L, s, &out, truncated(s));
    if (enter_trailing(s) != 0) return fail(L, s, &out, "out of memory");
  }
  release(s);
  luaL_pushresult(&out);
  return 1;
}

/* Gives out everything `s`'s deflater holds back, ending at a byte's edge
 * with an empty stored block (00 00 ff ff). A call that drains a block
 * written while the lookahead was compressed does nothing else, so a call
 * that leaves room in `buffer` may still leave input behind and the last
 * block unwritten. Only a call that starts with nothing to drain and ends
 * with nothing held wrote that block. Where the last block itself had to
 * be drained, more empty blocks follow it, and decode to nothing.
 * Returns NULL, or why it failed, as deflate_chunk does. */
static const char *deflate_sync (struct stream *s, luaL_Buffer *out) {
  unsigned char buffer[8192];
  tdefl_compressor *d = s->tdefl;
  for (;;) {
    int fresh = d->m_output_flush_remaining == 0;
    size_t in_size = 0;
    size_t out_size = sizeof buffer;
    /* A fault takes the encoder away, as in deflate_chunk; an empty
     * string, not NULL, as in stream_finish. */
    tdefl_compressor *encoder = COSMIC_FAULT("tdefl_compress") ? NULL : d;
    tdefl_status status = tdefl_compress(encoder, "", &in_size, buffer,
                                         &out_size, TDEFL_SYNC_FLUSH);
    luaL_addlstring(out, (const char *)buffer, out_size);
    if (status != TDEFL_STATUS_OKAY) return "the deflate encoder failed";
    if (fresh && d->m_output_flush_remaining == 0 && d->m_lookahead_size == 0) {
      return NULL;
    }
  }
}

static int stream_flush (lua_State *L) {
  struct stream *s = checked_stream(L);
  luaL_argcheck(L, s->op == OP_DEFLATE, 1, "only a deflater is flushed");
  begin(s);
  luaL_Buffer out;
  luaL_buffinit(L, &out);
  gzip_write_header(s, &out);
  const char *why = deflate_sync(s, &out);
  if (why != NULL) return fail(L, s, &out, why);
  luaL_pushresult(&out);
  s->finished = 0;
  return 1;
}

static int stream_done (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  lua_pushboolean(L, s->ended);
  return 1;
}

static int stream_pending (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  lua_pushboolean(L, s->more);
  return 1;
}

static int stream_rest (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  lua_pushlstring(L, s->rest.p == NULL ? "" : (const char *)s->rest.p,
                  s->rest.len);
  return 1;
}

/* `__close`: the stream ends here, as after an error. `rest` stays. */
static int stream_close (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  s->finished = 1;
  release(s);
  return 0;
}

/* `__gc`: as `__close`, and `rest` goes too. A finalizer elsewhere can
 * still hand the object back to Lua afterward, so it is left finished:
 * every method that would reach the freed state throws instead. */
static int stream_gc (lua_State *L) {
  struct stream *s = luaL_checkudata(L, 1, STREAM_TYPE);
  s->finished = 1;
  release(s);
  cosmic_free(s->rest.p);
  memset(&s->rest, 0, sizeof s->rest);
  return 0;
}

static int compress_crc32 (lua_State *L) {
  size_t len;
  const char *data = luaL_checklstring(L, 1, &len);
  lua_Integer crc = luaL_optinteger(L, 2, 0);
  luaL_argcheck(L, crc >= 0 && crc <= 0xffffffff, 2,
                "a CRC-32 is 0 to 0xffffffff");
  lua_pushinteger(L, (lua_Integer)crc32_add((uint32_t)crc, data, len));
  return 1;
}

static const luaL_Reg stream_methods[] = {
  {"update", stream_update}, {"finish", stream_finish},
  {"done", stream_done},     {"pending", stream_pending},
  {"rest", stream_rest},     {"flush", stream_flush},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"inflater", inflater},     {"deflater", deflater},
  {"xz_decoder", xz_decoder}, {"bz2_decoder", bz2_decoder},
  {"zstd_decoder", zstd_decoder}, {"zstd_encoder", zstd_encoder},
  {"crc32", compress_crc32},  {NULL, NULL},
};

/* ---- one-shot raw deflate, for bytes C keeps rather than Lua ---- */

/* tdefl's output callback: appends a piece of the stream to a `bytes`. */
static mz_bool put_bytes (const void *data, int len, void *user) {
  return bytes_append(user, data, (size_t)len) == 0;
}

unsigned char *cosmic_deflate_raw (const void *data, size_t len,
                                   size_t *out_len) {
  tdefl_compressor *d = take_tdefl();
  if (d == NULL) return NULL;
  struct bytes out = {NULL, 0, 0};
  mz_uint flags = tdefl_create_comp_flags_from_zip_params(
      MZ_DEFAULT_LEVEL, -15, MZ_DEFAULT_STRATEGY);
  tdefl_status status = tdefl_init(d, put_bytes, &out, (int)flags);
  if (status == TDEFL_STATUS_OKAY) {
    status = tdefl_compress_buffer(d, data, len, TDEFL_FINISH);
  }
  give_tdefl(d);
  /* Even no input ends in a final block, so a finished stream is never
   * empty and `out.p` is never NULL beside it. */
  if (status != TDEFL_STATUS_DONE || out.p == NULL) {
    cosmic_free(out.p);
    return NULL;
  }
  *out_len = out.len;
  return out.p;
}

bool cosmic_stored_chunk (const void *data, size_t len) {
  return len > 0 && *(const unsigned char *)data == (unsigned char)LUA_SIGNATURE[0];
}

const char *cosmic_inflate_raw (const void *data, size_t len, size_t max,
                                unsigned char **out, size_t *out_len) {
  *out = NULL;
  *out_len = 0;
  if (max > SIZE_MAX / 2) max = SIZE_MAX / 2;
  wuffs_deflate__decoder *d = cosmic_malloc(sizeof__wuffs_deflate__decoder());
  if (d == NULL) return "not enough memory";
  wuffs_base__status status = wuffs_deflate__decoder__initialize(
      d, sizeof__wuffs_deflate__decoder(), WUFFS_VERSION, 0);
  if (status.repr != NULL) abort(); /* as in [`start_decoder`] */
  wuffs_base__io_buffer src = wuffs_base__ptr_u8__reader((uint8_t *)data, len, true);
  unsigned char *buffer = NULL;
  size_t got = 0;
  /* The first block is a few times the compressed length, where what these
   * streams hold (sources, bytecode) nearly always fits, instead of
   * doubling up from 128 bytes one realloc at a time. */
  size_t room = len > max / 4 ? max : len * 4;
  if (room < 128) room = max < 128 ? max : 128;
  const char *why = NULL;
  for (;;) {
    /* One byte past the room for the NUL the result carries. */
    unsigned char *grown = cosmic_realloc(buffer, room + 1);
    if (grown == NULL) {
      why = "not enough memory";
      break;
    }
    buffer = grown;
    wuffs_base__io_buffer dst = wuffs_base__ptr_u8__writer(buffer, room);
    dst.meta.wi = got;
    status = wuffs_deflate__decoder__transform_io(d, &dst, &src, wuffs_base__empty_slice_u8());
    got = dst.meta.wi;
    if (status.repr == NULL) {
      if (src.meta.ri != len) why = "the deflate stream is followed by more bytes";
      break;
    }
    if (status.repr != wuffs_base__suspension__short_write) {
      why = status.repr == wuffs_deflate__error__truncated_input
                ? "truncated deflate stream"
                : "the deflate stream is damaged";
      break;
    }
    if (room == max) {
      why = "the deflate stream decodes to more than the limit";
      break;
    }
    room = room > max / 2 ? max : room * 2;
  }
  cosmic_free(d);
  if (why != NULL) {
    cosmic_free(buffer);
    return why;
  }
  buffer[got] = '\0';
  *out = buffer;
  *out_len = got;
  return NULL;
}

int cosmic_open_compress (lua_State *L) {
  cosmic_metatable(L, STREAM_TYPE, stream_gc, stream_close, stream_methods);

  luaL_newlib(L, module);
  return 1;
}
