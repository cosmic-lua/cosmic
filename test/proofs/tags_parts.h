/* core/tags.c over a stand-in for its scanner, which returns anything
 * that core/tags.wuffs can. That one takes each number here from the
 * length of a slice (its `keep!`, `take!` and `decode!`), so its compiler
 * holds it inside the bytes given: a part and what a token takes lie
 * inside the text, and decode moves on wherever it has 8 bytes to write.
 *
 * The loops of tags.c end here by assumption: a tag has at most
 * ATTRIBUTES attributes, and a part is decoded in at most two rounds. */
#include "tags_wuffs.h"

size_t nondet_size (void);
uint32_t nondet_u32 (void);

static wuffs_base__status start_scanner (wuffs_tags__scanner *s, size_t size, uint64_t version, uint32_t options) {
  /* The scanner's getters return 0 for one without it. */
  s->private_impl.magic = WUFFS_BASE__MAGIC;
  return wuffs_base__make_status(NULL);
}

static uint32_t scan (wuffs_tags__scanner *s, wuffs_base__slice_u8 src) {
  __CPROVER_assert(src.len == 0 || __CPROVER_r_ok(src.ptr, src.len), "the scanner reads inside the text");
  s->private_impl.f_f_parts = nondet_u32();
  s->private_impl.f_f_quirks = nondet_u32();
  for (int i = 0; i < 4; i++) {
    size_t start = nondet_size(), length = nondet_size();
    __CPROVER_assume(start <= src.len && length <= src.len - start);
    s->private_impl.f_f_start[i] = start;
    s->private_impl.f_f_length[i] = length;
  }
  s->private_impl.f_f_taken = nondet_size();
  __CPROVER_assume(s->private_impl.f_f_taken <= src.len);
  return nondet_u32();
}

static uint32_t read_attribute (wuffs_tags__scanner *s, wuffs_base__slice_u8 src) {
  static int read;
  uint32_t kind = scan(s, src);
  __CPROVER_assume(read++ < ATTRIBUTES || kind != WUFFS_TAGS__ATTRIBUTE);
  return kind;
}

static uint32_t next (wuffs_tags__scanner *s, wuffs_base__slice_u8 src, uint32_t mode, wuffs_base__slice_u8 tag) {
  return scan(s, src);
}

static wuffs_base__empty_struct decode (wuffs_tags__scanner *s, wuffs_base__slice_u8 dst, wuffs_base__slice_u8 src, uint32_t how) {
  __CPROVER_assert(src.len == 0 || __CPROVER_r_ok(src.ptr, src.len), "decode reads inside the text");
  __CPROVER_assert(__CPROVER_w_ok(dst.ptr, dst.len), "decode writes inside its buffer");
  size_t written = nondet_size(), consumed = nondet_size();
  __CPROVER_assume(written <= dst.len && consumed <= src.len);
  __CPROVER_assume(consumed > 0 || src.len == 0 || dst.len < 8);
  static _Bool partly;
  __CPROVER_assume(!partly || consumed == src.len);
  partly = consumed != src.len;
  s->private_impl.f_f_written = written;
  s->private_impl.f_f_consumed = consumed;
  return wuffs_base__make_empty_struct();
}

#define wuffs_tags__scanner__initialize start_scanner
#define wuffs_tags__scanner__next next
#define wuffs_tags__scanner__attribute read_attribute
#define wuffs_tags__scanner__decode decode
#include "tags.c"
