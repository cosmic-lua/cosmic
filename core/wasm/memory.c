/* malloc, calloc and realloc for every C file of the wasm core, which its
 * build names by the names here (internal/build/wasm.zig). The allocator
 * that zig links for WASI adds its header to a size unchecked: one near the
 * end of a size_t wraps, and the block is a few bytes long. Like musl and
 * mimalloc, these refuse every size above PTRDIFF_MAX, and the last few below
 * it, which its header takes past it. */

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#undef malloc
#undef calloc
#undef realloc

/* The allocator's own names, which stdlib.h declared by the names here. */
void *malloc (size_t size);
void *calloc (size_t count, size_t size);
void *realloc (void *block, size_t size);

void *cosmic_wasm_malloc (size_t size);
void *cosmic_wasm_calloc (size_t count, size_t size);
void *cosmic_wasm_realloc (void *block, size_t size);

static bool refused (size_t size) {
  if (size <= PTRDIFF_MAX - 64) return false;
  errno = ENOMEM;
  return true;
}

void *cosmic_wasm_malloc (size_t size) { return refused(size) ? NULL : malloc(size); }

void *cosmic_wasm_calloc (size_t count, size_t size) {
  size_t whole = 0;
  if (__builtin_mul_overflow(count, size, &whole)) whole = SIZE_MAX;
  return refused(whole) ? NULL : calloc(count, size);
}

void *cosmic_wasm_realloc (void *block, size_t size) { return refused(size) ? NULL : realloc(block, size); }
