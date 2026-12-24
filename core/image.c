/* PNG, JPEG, GIF and WebP decoded whole into 8-bit RGBA by the vendored
 * Wuffs, the frames of an animation drawn one on the other, and the rows of
 * a PNG filtered for deflate, for cosmic/image.tl, which says what an image
 * is. */

#include "image.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "check.h"
#include "fail.h"
#include "image_change.h"
#include "image_jpeg.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"
#include "wuffs.h"

typedef enum {
  IMAGE_PNG,
  IMAGE_JPEG,
  IMAGE_GIF,
  IMAGE_WEBP,
} image_format;

static const char *const format_names[] = {"png", "jpeg", "gif", "webp", NULL};
static const char *const format_words[] = {"PNG", "JPEG", "GIF", "WebP"};

/* A decoder and the pixels it writes, with what they allocate on the C
 * heap. */
struct canvas {
  void *decoder;
  unsigned char *work;
  unsigned char *pixels;
  size_t work_len;
  uint32_t width;
  uint32_t height;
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

/* The fewest bytes of pixels between two full collections: what a loop that
 * drops each image may hold beside the one it reads. */
#define PIXELS_PER_COLLECTION ((lua_Integer)64 << 20)

/* The registry's key for the bytes given out since the last collection. */
static const char given_key;

/* Tells the collector of `len` bytes of pixels that Lua now owns. Lua counts
 * no byte of a block it did not allocate, so without this a loop over images
 * would fill the memory. A step of the collector does not help: it does the
 * same little work for any size. A full collection comes once the pixels are
 * as many as Lua's own memory, so its cost stays in proportion. May run
 * finalizers. */
static void pixels_given (lua_State *L, size_t len) {
  lua_rawgetp(L, LUA_REGISTRYINDEX, &given_key);
  lua_Integer given = lua_tointeger(L, -1) + (lua_Integer)len;
  lua_pop(L, 1);
  bool due = given >= PIXELS_PER_COLLECTION && given / 1024 >= lua_gc(L, LUA_GCCOUNT);
  lua_pushinteger(L, due ? 0 : given);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &given_key);
  if (due && lua_gc(L, LUA_GCISRUNNING)) lua_gc(L, LUA_GCCOLLECT);
}

/* Pushes the `len` bytes at `block` as a string that is the block itself,
 * with no copy: Lua frees it, even where making the string raises. A NUL
 * follows them. */
static void push_block (lua_State *L, unsigned char *block, size_t len) {
  lua_pushexternalstring(L, (const char *)block, len, block_alloc, NULL);
  pixels_given(L, len);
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

/* The bytes of the pixels of `c`. */
static size_t canvas_len (const struct canvas *c) {
  return (size_t)c->width * c->height * 4;
}

/* A copy of the pixels of `c`, which the caller frees, with a NUL after
 * them; or NULL where memory runs out. */
static unsigned char *canvas_copy (const struct canvas *c) {
  size_t len = canvas_len(c);
  unsigned char *copy = cosmic_malloc(len + 1);
  if (copy == NULL) return NULL;
  memcpy(copy, c->pixels, len);
  copy[len] = '\0';
  return copy;
}

/* Makes `c`, which holds nothing, a decoder of the image in `source` with
 * room for its pixels, and reads the header. Returns 0; or frees `c`,
 * pushes nil and a Failure and returns 2. Nothing is allocated for the
 * pixels before the size in the header is held to `max_pixels`. */
static int canvas_open (lua_State *L, struct canvas *c, image_format format,
                        wuffs_base__io_buffer *source, lua_Integer max_pixels) {
  size_t size = decoder_size(format);
  c->decoder = cosmic_malloc(size);
  if (c->decoder == NULL) return cosmic_failure(L, "image: out of memory");
  wuffs_base__status status = decoder_begin(format, c->decoder, size);
  if (status.repr != NULL) return refused(L, c, format, status);

  wuffs_base__image_config config = wuffs_base__null_image_config();
  status = wuffs_base__image_decoder__decode_image_config(c->decoder, &config, source);
  if (status.repr != NULL) return refused(L, c, format, status);
  uint32_t width = wuffs_base__pixel_config__width(&config.pixcfg);
  uint32_t height = wuffs_base__pixel_config__height(&config.pixcfg);
  uint64_t count = (uint64_t)width * height;
  if (count == 0) {
    canvas_free(c);
    lua_pushfstring(L, "image: the %s has no pixels", format_words[format]);
    return cosmic_failure_from_top(L);
  }
  if (count > (uint64_t)max_pixels) {
    canvas_free(c);
    lua_pushfstring(L, "image: %I x %I is over the limit of %I pixels",
                    (LUAI_UACINT)width, (LUAI_UACINT)height, (LUAI_UACINT)max_pixels);
    return cosmic_failure_from_top(L);
  }

  /* Every format caps a side at 0xffffff or less, so four bytes a pixel do
   * not overflow 64 bits. Zeroed, both of them, so that no image can show
   * what the heap held before. The byte past the end is Lua's NUL. */
  uint64_t room = count * 4;
  uint64_t work = wuffs_base__image_decoder__workbuf_len(c->decoder).max_incl;
  if (room < SIZE_MAX && work < SIZE_MAX) {
    c->pixels = cosmic_calloc(1, (size_t)room + 1);
    c->work = cosmic_calloc(1, (size_t)work + 1);
  }
  if (c->pixels == NULL || c->work == NULL) {
    canvas_free(c);
    return cosmic_failure(L, "image: out of memory");
  }
  c->width = width;
  c->height = height;
  c->work_len = (size_t)work;
  return 0;
}

/* Decodes the next frame in `source` onto the pixels of `c`, by `blend`. */
static wuffs_base__status canvas_decode (struct canvas *c, wuffs_base__io_buffer *source,
                                         wuffs_base__pixel_blend blend) {
  wuffs_base__pixel_config config = wuffs_base__null_pixel_config();
  wuffs_base__pixel_config__set(&config, WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL,
                                WUFFS_BASE__PIXEL_SUBSAMPLING__NONE, c->width, c->height);
  wuffs_base__pixel_buffer pixels;
  wuffs_base__status status = wuffs_base__pixel_buffer__set_from_slice(
      &pixels, &config, wuffs_base__make_slice_u8(c->pixels, canvas_len(c)));
  if (status.repr != NULL) return status;
  return wuffs_base__image_decoder__decode_frame(
      c->decoder, &pixels, source, blend, wuffs_base__make_slice_u8(c->work, c->work_len), NULL);
}

/* The arguments of `decode` and `frames`: the format and the limit, with
 * `*source` over the bytes. */
static image_format check_image (lua_State *L, wuffs_base__io_buffer *source,
                                 lua_Integer *max_pixels) {
  image_format format = (image_format)luaL_checkoption(L, 1, NULL, format_names);
  size_t len;
  const char *bytes = luaL_checklstring(L, 2, &len);
  *max_pixels = luaL_checkinteger(L, 3);
  luaL_argcheck(L, *max_pixels > 0, 3, "the pixel limit must be positive");
  *source = wuffs_base__ptr_u8__reader((uint8_t *)bytes, len, true);
  return format;
}

/* decode(format, bytes, max_pixels): the pixels as a string of four bytes
 * each (red, green, blue, alpha; not premultiplied), row by row from the
 * top, the width and the height; or nil and a Failure. */
static int decode (lua_State *L) {
  wuffs_base__io_buffer source;
  lua_Integer max_pixels;
  image_format format = check_image(L, &source, &max_pixels);
  /* No call into Lua from here until the canvas is freed or given over, but
   * those of the refusals, which free it first. */
  struct canvas c = {0};
  int refusal = canvas_open(L, &c, format, &source, max_pixels);
  if (refusal != 0) return refusal;
  wuffs_base__status status = canvas_decode(&c, &source, WUFFS_BASE__PIXEL_BLEND__SRC);
  if (status.repr != NULL) return refused(L, &c, format, status);

  size_t room = canvas_len(&c);
  uint32_t width = c.width, height = c.height;
  unsigned char *done = c.pixels;
  c.pixels = NULL;
  canvas_free(&c);
  push_block(L, done, room);
  lua_pushinteger(L, (lua_Integer)width);
  lua_pushinteger(L, (lua_Integer)height);
  return 3;
}

#define FRAMES_TYPE "cosmic.image.frames"

/* The canvas of an animation, on which each frame is drawn over what the
 * one before it left. */
struct frames {
  /* With no decoder for a canvas that `draw` alone writes to, and nothing
   * at all once it is closed or has failed. */
  struct canvas canvas;
  image_format format;
  /* Where the decoder is in the image's bytes, which each call is given. */
  size_t at;
  /* What the canvas held before the last frame that is to be taken off
   * again was drawn, or NULL before the first such. */
  unsigned char *before;
  /* What is done with the last frame before the next is drawn, and where
   * that frame lies. */
  wuffs_base__animation_disposal disposal;
  wuffs_base__rect_ie_u32 place;
};

static void frames_free (struct frames *f) {
  canvas_free(&f->canvas);
  cosmic_free(f->before);
  f->before = NULL;
}

/* `__close` and `__gc`. */
static int frames_close (lua_State *L) {
  frames_free(luaL_checkudata(L, 1, FRAMES_TYPE));
  return 0;
}

/* Pushes frames that hold nothing yet. */
static struct frames *frames_push (lua_State *L, image_format format) {
  struct frames *f = lua_newuserdatauv(L, sizeof *f, 0);
  memset(f, 0, sizeof *f);
  f->format = format;
  f->disposal = WUFFS_BASE__ANIMATION_DISPOSAL__NONE;
  luaL_setmetatable(L, FRAMES_TYPE);
  return f;
}

/* The first argument, whose canvas is open. */
static struct frames *check_frames (lua_State *L) {
  struct frames *f = luaL_checkudata(L, 1, FRAMES_TYPE);
  if (f->canvas.pixels == NULL) luaL_error(L, "image: the frames are closed");
  return f;
}

/* Makes the canvas ready for a frame at `place`, which `disposal` is done
 * with after it: what was to be done with the frame before it is done now.
 * The background is transparent, as browsers have it, whatever colour the
 * file names. Returns false where memory runs out. */
static bool frames_turn (struct frames *f, wuffs_base__rect_ie_u32 place,
                         wuffs_base__animation_disposal disposal) {
  struct canvas *c = &f->canvas;
  if (f->disposal == WUFFS_BASE__ANIMATION_DISPOSAL__RESTORE_PREVIOUS) {
    memcpy(c->pixels, f->before, canvas_len(c));
  } else if (f->disposal == WUFFS_BASE__ANIMATION_DISPOSAL__RESTORE_BACKGROUND) {
    for (size_t y = f->place.min_incl_y; y < f->place.max_excl_y; y++) {
      memset(c->pixels + (y * c->width + f->place.min_incl_x) * 4, 0,
             (size_t)(f->place.max_excl_x - f->place.min_incl_x) * 4);
    }
  }
  if (disposal == WUFFS_BASE__ANIMATION_DISPOSAL__RESTORE_PREVIOUS) {
    if (f->before == NULL) f->before = cosmic_malloc(canvas_len(c));
    if (f->before == NULL) return false;
    memcpy(f->before, c->pixels, canvas_len(c));
  }
  f->disposal = disposal;
  f->place = place;
  return true;
}

/* Frees `f` and returns nil and a Failure. */
static int frames_out_of_memory (lua_State *L, struct frames *f) {
  frames_free(f);
  return cosmic_failure(L, "image: out of memory");
}

/* Pushes a copy of the canvas and returns 1; or as [`frames_out_of_memory`].
 * Pushing it may run a finalizer that closes `f`, so it comes last. */
static int push_canvas (lua_State *L, struct frames *f) {
  unsigned char *copy = canvas_copy(&f->canvas);
  if (copy == NULL) return frames_out_of_memory(L, f);
  push_block(L, copy, canvas_len(&f->canvas));
  return 1;
}

/* frames(format, bytes, max_pixels): the frames of the image, its width and
 * its height; or nil and a Failure. */
static int frames (lua_State *L) {
  wuffs_base__io_buffer source;
  lua_Integer max_pixels;
  image_format format = check_image(L, &source, &max_pixels);
  struct frames *f = frames_push(L, format);
  int refusal = canvas_open(L, &f->canvas, format, &source, max_pixels);
  if (refusal != 0) return refusal;
  f->at = source.meta.ri;
  pixels_given(L, canvas_len(&f->canvas));
  lua_pushinteger(L, (lua_Integer)f->canvas.width);
  lua_pushinteger(L, (lua_Integer)f->canvas.height);
  return 3;
}

/* canvas(width, height): frames that `draw` alone draws, on a transparent
 * canvas; or nil and a Failure where memory runs out. */
static int canvas (lua_State *L) {
  lua_Integer width = luaL_checkinteger(L, 1), height = luaL_checkinteger(L, 2);
  luaL_argcheck(L, width > 0 && width <= 0xffffff + 1, 1, "the width must be from 1 to 16777216");
  luaL_argcheck(L, height > 0 && height <= 0xffffff + 1, 2, "the height must be from 1 to 16777216");
  struct frames *f = frames_push(L, IMAGE_WEBP);
  f->canvas.width = (uint32_t)width;
  f->canvas.height = (uint32_t)height;
  uint64_t len = (uint64_t)width * (uint64_t)height * 4;
  if (len < SIZE_MAX) f->canvas.pixels = cosmic_calloc(1, (size_t)len);
  if (f->canvas.pixels == NULL) return frames_out_of_memory(L, f);
  pixels_given(L, (size_t)len);
  return 1;
}

/* next(frames, bytes): the canvas with the next frame drawn, and how long
 * it is shown in nanoseconds; false after the last; or nil and a Failure,
 * after which the frames are closed. */
static int frames_next (lua_State *L) {
  struct frames *f = check_frames(L);
  size_t len;
  const char *bytes = luaL_checklstring(L, 2, &len);
  struct canvas *c = &f->canvas;
  luaL_argcheck(L, c->decoder != NULL, 1, "the frames are drawn one by one");
  luaL_argcheck(L, f->at <= len, 2, "the bytes are not those of the frames");

  wuffs_base__io_buffer source = wuffs_base__ptr_u8__reader((uint8_t *)bytes, len, true);
  source.meta.ri = f->at;
  wuffs_base__frame_config config = wuffs_base__null_frame_config();
  wuffs_base__status status =
      wuffs_base__image_decoder__decode_frame_config(c->decoder, &config, &source);
  if (status.repr == wuffs_base__note__end_of_data &&
      wuffs_base__image_decoder__num_decoded_frames(c->decoder) > 0) {
    lua_pushboolean(L, false);
    lua_pushinteger(L, 0);
    return 2;
  }
  if (status.repr == NULL) {
    if (!frames_turn(f, wuffs_base__frame_config__bounds(&config),
                     wuffs_base__frame_config__disposal(&config))) {
      return frames_out_of_memory(L, f);
    }
    status = canvas_decode(c, &source,
                           wuffs_base__frame_config__overwrite_instead_of_blend(&config)
                               ? WUFFS_BASE__PIXEL_BLEND__SRC
                               : WUFFS_BASE__PIXEL_BLEND__SRC_OVER);
  }
  if (status.repr != NULL) {
    cosmic_free(f->before);
    f->before = NULL;
    return refused(L, c, f->format, status);
  }
  f->at = source.meta.ri;
  /* A millisecond is 705600 flicks, so a nanosecond is 441/625 of one. The
   * longest a file can name is under 2^46 flicks. */
  lua_Integer duration = (lua_Integer)(wuffs_base__frame_config__duration(&config) * 625 / 441);
  int results = push_canvas(L, f);
  if (results != 1) return results;
  lua_pushinteger(L, duration);
  return 2;
}

/* draw(frames, rgba, width, height, left, top, over, clear): the canvas
 * with the frame `rgba` drawn at `left` and `top`, blended with what is
 * there where `over`, and cleared before the next where `clear`; or nil and
 * a Failure where memory runs out, after which the frames are closed. */
static int frames_draw (lua_State *L) {
  struct frames *f = check_frames(L);
  struct canvas *c = &f->canvas;
  size_t len;
  const char *rgba = luaL_checklstring(L, 2, &len);
  int width = cosmic_checkint(L, 3), height = cosmic_checkint(L, 4);
  int left = cosmic_checkint(L, 5), top = cosmic_checkint(L, 6);
  bool over = lua_toboolean(L, 7), clear = lua_toboolean(L, 8);
  luaL_argcheck(L, width > 0 && left >= 0 && (uint64_t)left + (uint64_t)width <= c->width, 3,
                "the frame must lie on the canvas");
  luaL_argcheck(L, height > 0 && top >= 0 && (uint64_t)top + (uint64_t)height <= c->height, 4,
                "the frame must lie on the canvas");
  size_t row = (size_t)width * 4;
  luaL_argcheck(L, len == row * (size_t)height, 2, "the pixels must be width * height * 4 bytes");

  frames_turn(f, wuffs_base__make_rect_ie_u32((uint32_t)left, (uint32_t)top,
                                              (uint32_t)left + (uint32_t)width,
                                              (uint32_t)top + (uint32_t)height),
              clear ? WUFFS_BASE__ANIMATION_DISPOSAL__RESTORE_BACKGROUND
                    : WUFFS_BASE__ANIMATION_DISPOSAL__NONE);
  wuffs_base__pixel_swizzler swizzler;
  wuffs_base__pixel_format pixels =
      wuffs_base__make_pixel_format(WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL);
  wuffs_base__slice_u8 none = wuffs_base__empty_slice_u8();
  wuffs_base__status status = wuffs_base__pixel_swizzler__prepare(
      &swizzler, pixels, none, pixels, none,
      over ? WUFFS_BASE__PIXEL_BLEND__SRC_OVER : WUFFS_BASE__PIXEL_BLEND__SRC);
  if (status.repr != NULL) luaL_error(L, "image: %s", status.repr);
  for (size_t y = 0; y < (size_t)height; y++) {
    unsigned char *to = c->pixels + (((size_t)top + y) * c->width + (size_t)left) * 4;
    wuffs_base__pixel_swizzler__swizzle_interleaved_from_slice(
        &swizzler, wuffs_base__make_slice_u8(to, row), none,
        wuffs_base__make_slice_u8((uint8_t *)rgba + y * row, row));
  }
  return push_canvas(L, f);
}

static const luaL_Reg frames_methods[] = {
  {"next", frames_next},
  {"draw", frames_draw},
  {NULL, NULL},
};

/* The pixels that are the first three arguments: a string of four bytes
 * each, the width and the height. Raises where they do not fit. */
static const unsigned char *check_pixels (lua_State *L, int *width, int *height) {
  size_t len;
  const char *rgba = luaL_checklstring(L, 1, &len);
  *width = cosmic_checkint(L, 2);
  *height = cosmic_checkint(L, 3);
  luaL_argcheck(L, *width > 0, 2, "the width must be positive");
  luaL_argcheck(L, *height > 0, 3, "the height must be positive");
  /* Under 2^62, so the product does not overflow. */
  luaL_argcheck(L, len % 4 == 0 && len / 4 == (uint64_t)*width * (uint64_t)*height, 1,
                "the pixels must be width * height * 4 bytes");
  return (const unsigned char *)rgba;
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
  int width, height;
  const unsigned char *rgba = check_pixels(L, &width, &height);
  size_t len = (size_t)width * (size_t)height * 4;

  bool opaque = true;
  for (size_t i = 3; i < len && opaque; i += 4) opaque = rgba[i] == 255;
  size_t step = opaque ? 3 : 4, row_len = (size_t)width * step;
  /* The rows before and after packing, then the five candidates. */
  unsigned char *work = cosmic_calloc(7, row_len);
  /* A row of one pixel grows by a quarter, so the rows of an image that
   * fits may not. */
  uint64_t size = (uint64_t)height * (row_len + 1);
  unsigned char *rows = work == NULL || size >= SIZE_MAX ? NULL : cosmic_malloc((size_t)size + 1);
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
  push_block(L, rows, (size_t)size);
  lua_pushboolean(L, opaque);
  return 2;
}

/* turn(rgba, width, height, orientation): the pixels as they are shown; or
 * nil and a Failure where memory runs out. */
static int turn (lua_State *L) {
  int width, height;
  const unsigned char *rgba = check_pixels(L, &width, &height);
  int orientation = cosmic_checkint(L, 4);
  luaL_argcheck(L, orientation >= 1 && orientation <= 8, 4, "the orientation must be from 1 to 8");
  unsigned char *turned = cosmic_turned(rgba, (size_t)width, (size_t)height, orientation);
  if (turned == NULL) return cosmic_failure(L, "image: out of memory");
  push_block(L, turned, (size_t)width * (size_t)height * 4);
  return 1;
}

/* resize(rgba, width, height, new_width, new_height): the pixels at another
 * size; or nil and a Failure where memory runs out. */
static int resize (lua_State *L) {
  int width, height;
  const unsigned char *rgba = check_pixels(L, &width, &height);
  int new_width = cosmic_checkint(L, 4), new_height = cosmic_checkint(L, 5);
  luaL_argcheck(L, new_width > 0, 4, "the new width must be positive");
  luaL_argcheck(L, new_height > 0, 5, "the new height must be positive");
  unsigned char *resized = cosmic_resized(rgba, (size_t)width, (size_t)height, (size_t)new_width, (size_t)new_height);
  if (resized == NULL) return cosmic_failure(L, "image: out of memory");
  push_block(L, resized, (size_t)new_width * (size_t)new_height * 4);
  return 1;
}

/* jpeg(rgba, width, height, quality): the pixels as a JPEG; or nil and a
 * Failure where memory runs out. */
static int jpeg (lua_State *L) {
  int width, height;
  const unsigned char *rgba = check_pixels(L, &width, &height);
  int quality = cosmic_checkint(L, 4);
  luaL_argcheck(L, width <= COSMIC_JPEG_MAX_SIDE, 2, "the width must be at most 65535");
  luaL_argcheck(L, height <= COSMIC_JPEG_MAX_SIDE, 3, "the height must be at most 65535");
  luaL_argcheck(L, quality >= 1 && quality <= 100, 4, "the quality must be from 1 to 100");
  size_t len;
  unsigned char *bytes = cosmic_jpeg(rgba, (size_t)width, (size_t)height, quality, &len);
  if (bytes == NULL) return cosmic_failure(L, "image: out of memory");
  push_block(L, bytes, len);
  return 1;
}

static const luaL_Reg module[] = {
  {"canvas", canvas},
  {"decode", decode},
  {"filter", filter},
  {"frames", frames},
  {"jpeg", jpeg},
  {"resize", resize},
  {"turn", turn},
  {NULL, NULL},
};

int cosmic_open_image (lua_State *L) {
  cosmic_metatable(L, FRAMES_TYPE, frames_close, frames_close, frames_methods);
  luaL_newlib(L, module);
  return 1;
}
