/* PNG and JPEG decoded whole into 8-bit RGBA by the vendored Wuffs, for
 * cosmic/image.tl, which says what an image is. */

#include "image.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "fail.h"
#include "lauxlib.h"
#include "memory.h"
#include "wuffs.h"

typedef enum {
  IMAGE_PNG,
  IMAGE_JPEG,
} image_format;

static const char *const format_names[] = {"png", "jpeg", NULL};
static const char *const format_words[] = {"PNG", "JPEG"};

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
  size_t size = format == IMAGE_PNG ? sizeof__wuffs_png__decoder() : sizeof__wuffs_jpeg__decoder();
  c.decoder = cosmic_malloc(size);
  if (c.decoder == NULL) return cosmic_failure(L, "image: out of memory");
  wuffs_base__status status =
      format == IMAGE_PNG
          ? wuffs_png__decoder__initialize(c.decoder, size, WUFFS_VERSION, 0)
          : wuffs_jpeg__decoder__initialize(c.decoder, size, WUFFS_VERSION, 0);
  if (status.repr != NULL) return refused(L, &c, format, status);
  wuffs_base__image_decoder *decoder = c.decoder;

  wuffs_base__io_buffer source = wuffs_base__ptr_u8__reader((uint8_t *)bytes, len, true);
  wuffs_base__image_config config = wuffs_base__null_image_config();
  status = wuffs_base__image_decoder__decode_image_config(decoder, &config, &source);
  if (status.repr != NULL) return refused(L, &c, format, status);
  uint32_t width = wuffs_base__pixel_config__width(&config.pixcfg);
  uint32_t height = wuffs_base__pixel_config__height(&config.pixcfg);
  uint64_t count = (uint64_t)width * height;
  if (count > (uint64_t)max_pixels) {
    canvas_free(&c);
    lua_pushfstring(L, "image: %I x %I is over the limit of %I pixels",
                    (LUAI_UACINT)width, (LUAI_UACINT)height, (LUAI_UACINT)max_pixels);
    return cosmic_failure_from_top(L);
  }

  /* Both formats cap a side at 65535 or 0xffffff, so four bytes a pixel do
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

static const luaL_Reg module[] = {
  {"decode", decode},
  {NULL, NULL},
};

int cosmic_open_image (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
