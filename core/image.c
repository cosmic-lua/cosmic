/* PNG, JPEG, GIF and WebP decoded whole into 8-bit RGBA by the vendored
 * Wuffs, and the rows of a PNG filtered for deflate, for cosmic/image.tl, which says what
 * an image is. */

#include "image.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "fail.h"
#include "lauxlib.h"
#include "memory.h"
#include "wuffs.h"

typedef enum {
  IMAGE_PNG,
  IMAGE_JPEG,
  IMAGE_GIF,
  IMAGE_WEBP,
} image_format;

static const char *const format_names[] = {"png", "jpeg", "gif", "webp", NULL};
static const char *const format_words[] = {"PNG", "JPEG", "GIF", "WebP"};

/* What one decode allocates on the C heap. */
struct canvas {
  void *decoder;
  unsigned char *work;
  unsigned char *pixels;
};

/* Frees what `c` holds. Safe on one already freed. */
static void canvas_free (struct canvas *c) {
  cosmic_free(c->decoder);
  cosmic_free(c->work);
  cosmic_free(c->pixels);
  memset(c, 0, sizeof *c);
}

/* How Lua frees a block it was given as a string. */
static void *block_alloc (void *user, void *block, size_t old_size, size_t size) {
  (void)user;
  (void)old_size;
  if (size == 0) cosmic_free(block);
  return NULL;
}

/* Pushes the `len` bytes at `block` as a string that is the block itself,
 * with no copy: Lua frees it, even where making the string raises. A NUL
 * follows them. Lua counts no byte of such a block, so the collector is told
 * of them: without that a loop over images would hold every one. */
static void push_block (lua_State *L, unsigned char *block, size_t len) {
  lua_pushexternalstring(L, (const char *)block, len, block_alloc, NULL);
  if (lua_gc(L, LUA_GCISRUNNING)) lua_gc(L, LUA_GCSTEP, len);
}

/* Frees `c` and returns nil and a Failure of `status`, in Wuffs' own words
 * ("#png: bad checksum") after the format's name. An image that is whole
 * but asks for what Wuffs has not is not corrupt. */
static int refused (lua_State *L, struct canvas *c, image_format format,
                    wuffs_base__status status) {
  canvas_free(c);
  const char *colon = strstr(status.repr, ": ");
  const char *words = colon == NULL ? status.repr : colon + 2;
  if (strcmp(words, "truncated input") == 0 || status.repr == wuffs_base__suspension__short_read) {
    lua_pushfstring(L, "image: truncated %s", format_words[format]);
  } else {
    lua_pushfstring(L, "image: %s %s (%s)",
                    strncmp(words, "unsupported", 11) == 0 ? "cannot read this" : "corrupt",
                    format_words[format], words);
  }
  return cosmic_failure_from_top(L);
}

/* The bytes that `format`'s decoder takes. */
static size_t decoder_size (image_format format) {
  switch (format) {
    case IMAGE_PNG: return sizeof__wuffs_png__decoder();
    case IMAGE_JPEG: return sizeof__wuffs_jpeg__decoder();
    case IMAGE_GIF: return sizeof__wuffs_gif__decoder();
    default: return sizeof__wuffs_webp__decoder();
  }
}

/* Makes the `size` bytes at `decoder` a decoder of `format`. A GIF's keeps
 * to the size in the header, where its first frame would leave it, and
 * passes over pixels after the frame's last, as browsers do. */
static wuffs_base__status decoder_begin (image_format format, void *decoder, size_t size) {
  switch (format) {
    case IMAGE_PNG: return wuffs_png__decoder__initialize(decoder, size, WUFFS_VERSION, 0);
    case IMAGE_JPEG: return wuffs_jpeg__decoder__initialize(decoder, size, WUFFS_VERSION, 0);
    case IMAGE_WEBP: return wuffs_webp__decoder__initialize(decoder, size, WUFFS_VERSION, 0);
    default: break;
  }
  wuffs_base__status status = wuffs_gif__decoder__initialize(decoder, size, WUFFS_VERSION, 0);
  if (status.repr != NULL) return status;
  status = wuffs_gif__decoder__set_quirk(decoder, WUFFS_GIF__QUIRK_IMAGE_BOUNDS_ARE_STRICT, 1);
  if (status.repr != NULL) return status;
  return wuffs_gif__decoder__set_quirk(decoder, WUFFS_GIF__QUIRK_IGNORE_TOO_MUCH_PIXEL_DATA, 1);
}

/* decode(format, bytes, max_pixels): the pixels as a string of four bytes
 * each (red, green, blue, alpha; not premultiplied), row by row from the
 * top, the width and the height; or nil and a Failure. Nothing is allocated
 * for the pixels before the size in the header is held to `max_pixels`. */
static int decode (lua_State *L) {
  image_format format = (image_format)luaL_checkoption(L, 1, NULL, format_names);
  size_t len;
  const char *bytes = luaL_checklstring(L, 2, &len);
  lua_Integer max_pixels = luaL_checkinteger(L, 3);
  luaL_argcheck(L, max_pixels > 0, 3, "the pixel limit must be positive");

  /* No call into Lua from here until the canvas is freed or given over, but
   * those of the refusals, which free it first. */
  struct canvas c = {NULL, NULL, NULL};
  size_t size = decoder_size(format);
  c.decoder = cosmic_malloc(size);
  if (c.decoder == NULL) return cosmic_failure(L, "image: out of memory");
  wuffs_base__status status = decoder_begin(format, c.decoder, size);
  if (status.repr != NULL) return refused(L, &c, format, status);
  wuffs_base__image_decoder *decoder = c.decoder;

  wuffs_base__io_buffer source = wuffs_base__ptr_u8__reader((uint8_t *)bytes, len, true);
  wuffs_base__image_config config = wuffs_base__null_image_config();
  status = wuffs_base__image_decoder__decode_image_config(decoder, &config, &source);
  if (status.repr != NULL) return refused(L, &c, format, status);
  uint32_t width = wuffs_base__pixel_config__width(&config.pixcfg);
  uint32_t height = wuffs_base__pixel_config__height(&config.pixcfg);
  uint64_t count = (uint64_t)width * height;
  if (count == 0) {
    canvas_free(&c);
    lua_pushfstring(L, "image: the %s has no pixels", format_words[format]);
    return cosmic_failure_from_top(L);
  }
  if (count > (uint64_t)max_pixels) {
    canvas_free(&c);
    lua_pushfstring(L, "image: %I x %I is over the limit of %I pixels",
                    (LUAI_UACINT)width, (LUAI_UACINT)height, (LUAI_UACINT)max_pixels);
    return cosmic_failure_from_top(L);
  }

  /* Every format caps a side at 0xffffff or less, so four bytes a pixel do
   * not overflow 64 bits. Zeroed, both of them, so that no image can show
   * what the heap held before. The byte past the end is Lua's NUL. */
  uint64_t room = count * 4;
  uint64_t work = wuffs_base__image_decoder__workbuf_len(decoder).max_incl;
  if (room < SIZE_MAX && work < SIZE_MAX) {
    c.pixels = cosmic_calloc(1, (size_t)room + 1);
    c.work = cosmic_calloc(1, (size_t)work + 1);
  }
  if (c.pixels == NULL || c.work == NULL) {
    canvas_free(&c);
    return cosmic_failure(L, "image: out of memory");
  }

  wuffs_base__pixel_buffer pixels;
  wuffs_base__pixel_config__set(&config.pixcfg, WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL,
                                WUFFS_BASE__PIXEL_SUBSAMPLING__NONE, width, height);
  status = wuffs_base__pixel_buffer__set_from_slice(
      &pixels, &config.pixcfg, wuffs_base__make_slice_u8(c.pixels, (size_t)room));
  if (status.repr == NULL) {
    status = wuffs_base__image_decoder__decode_frame(
        decoder, &pixels, &source, WUFFS_BASE__PIXEL_BLEND__SRC,
        wuffs_base__make_slice_u8(c.work, (size_t)work), NULL);
  }
  if (status.repr != NULL) return refused(L, &c, format, status);

  unsigned char *done = c.pixels;
  c.pixels = NULL;
  canvas_free(&c);
  push_block(L, done, (size_t)room);
  lua_pushinteger(L, (lua_Integer)width);
  lua_pushinteger(L, (lua_Integer)height);
  return 3;
}

/* What a filter writes for the byte `x`, given `a` to its left, `b` above
 * and `c` above to the left: the predictor PNG names Paeth. */
static unsigned char paeth (int a, int b, int c) {
  int pa = abs(b - c), pb = abs(a - c), pc = abs(a + b - 2 * c);
  return (unsigned char)(pa <= pb && pa <= pc ? a : pb <= pc ? b : c);
}

/* What `filter` (0 to 4, PNG's own numbers) writes for `x`. */
static inline __attribute__((always_inline)) unsigned char filtered (int filter, int x, int a, int b,
                                                                     int c) {
  switch (filter) {
    case 0: return (unsigned char)x;
    case 1: return (unsigned char)(x - a);
    case 2: return (unsigned char)(x - b);
    case 3: return (unsigned char)(x - (a + b) / 2);
    default: return (unsigned char)(x - paeth(a, b, c));
  }
}

/* Writes `row`, `len` bytes of pixels of `step` bytes each, to `out` as
 * `filter` has it, from the row above it. Returns the sum of the bytes'
 * sizes as signed numbers, which is small where deflate will do well. It is
 * inlined for each filter, so that each is a loop of its own, which clang
 * makes a vector loop. A row is under 2^33 bytes, but its sum is only a
 * guess at a size, so it may wrap. */
static inline __attribute__((always_inline)) uint32_t filter_row (
    int filter, const unsigned char *restrict row, const unsigned char *restrict above, size_t len,
    size_t step, unsigned char *restrict out) {
  for (size_t i = 0; i < step; i++) out[i] = filtered(filter, row[i], 0, above[i], 0);
  for (size_t i = step; i < len; i++) {
    out[i] = filtered(filter, row[i], row[i - step], above[i], above[i - step]);
  }
  uint32_t sum = 0;
  for (size_t i = 0; i < len; i++) sum += out[i] < 128 ? out[i] : 256u - out[i];
  return sum;
}

/* filter(rgba, width, height): the rows of a PNG's data before deflate,
 * each its filter's number and its bytes, and whether every pixel is
 * opaque: the rows then hold three bytes a pixel, else four. The filter is
 * the one whose bytes are smallest, row by row. nil and a Failure where
 * memory runs out. */
static int filter (lua_State *L) {
  size_t len;
  const unsigned char *rgba = (const unsigned char *)luaL_checklstring(L, 1, &len);
  lua_Integer width = luaL_checkinteger(L, 2), height = luaL_checkinteger(L, 3);
  luaL_argcheck(L, width > 0 && width <= INT32_MAX, 2, "the width must be from 1 to 2147483647");
  luaL_argcheck(L, height > 0 && height <= INT32_MAX, 3, "the height must be from 1 to 2147483647");
  /* Under 2^62, so neither product overflows. */
  luaL_argcheck(L, len % 4 == 0 && len / 4 == (uint64_t)width * (uint64_t)height, 1,
                "the pixels must be width * height * 4 bytes");

  bool opaque = true;
  for (size_t i = 3; i < len && opaque; i += 4) opaque = rgba[i] == 255;
  size_t step = opaque ? 3 : 4, row_len = (size_t)width * step;
  /* The rows before and after packing, then the five candidates. */
  unsigned char *work = cosmic_calloc(7, row_len);
  size_t size = (size_t)height * (row_len + 1);
  unsigned char *rows = work == NULL ? NULL : cosmic_malloc(size + 1);
  if (rows == NULL) {
    cosmic_free(work);
    return cosmic_failure(L, "image: out of memory");
  }
  unsigned char *above = work, *row = work + row_len, *tried = row + row_len;
  for (size_t y = 0; y < (size_t)height; y++) {
    const unsigned char *from = rgba + y * (size_t)width * 4;
    for (size_t x = 0; x < (size_t)width; x++) memcpy(row + x * step, from + x * 4, step);
    uint32_t sums[5] = {
      filter_row(0, row, above, row_len, step, tried),
      filter_row(1, row, above, row_len, step, tried + row_len),
      filter_row(2, row, above, row_len, step, tried + 2 * row_len),
      filter_row(3, row, above, row_len, step, tried + 3 * row_len),
      filter_row(4, row, above, row_len, step, tried + 4 * row_len),
    };
    int best = 0;
    for (int f = 1; f < 5; f++) {
      if (sums[f] < sums[best]) best = f;
    }
    unsigned char *to = rows + y * (row_len + 1);
    to[0] = (unsigned char)best;
    memcpy(to + 1, tried + (size_t)best * row_len, row_len);
    unsigned char *spare = above;
    above = row;
    row = spare;
  }
  rows[size] = '\0';
  cosmic_free(work);
  push_block(L, rows, size);
  lua_pushboolean(L, opaque);
  return 2;
}

static const luaL_Reg module[] = {
  {"decode", decode},
  {"filter", filter},
  {NULL, NULL},
};

int cosmic_open_image (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
