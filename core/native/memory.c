/* The memory of each program of the native host, in place of wabt's own
 * (vendor/wabt/wasm2c/wasm-rt-mem-impl.c), which moves all of it each time
 * that it grows. Here a memory has more addresses than it uses, and moves
 * only once it has used them. No page takes room before it is written.
 *
 * It is also how a program that computes is ended: each access of memory
 * compares with the memory's size, so a size of 0 traps at the next one
 * (`stop` of host.c). A program that grows its memory at that moment
 * finds that it was stopped, and sets the size to 0 again. */

#include "inside.h"

#include <string.h>
#include <sys/mman.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#endif

/* The addresses that a program starts with. Most never need more. */
#define RESERVED_FIRST (64ull << 20)

static uint8_t *reserve (size_t size) {
  int flags = MAP_PRIVATE | MAP_ANONYMOUS;
#if defined(MAP_NORESERVE)
  flags |= MAP_NORESERVE;
#endif
  void *data = mmap(NULL, size, PROT_READ | PROT_WRITE, flags, -1, 0);
  return data == MAP_FAILED ? NULL : data;
}

static program *program_of (wasm_rt_memory_t *memory) {
  return (program *)(void *)((char *)memory - offsetof(program, core.w2c_memory));
}

static void resize (program *p, wasm_rt_memory_t *memory, uint64_t pages) {
  memory->pages = pages;
  p->length = pages * WASM_DEFAULT_PAGE_SIZE;
  /* Whoever stops the program sets `stopped` first, and then the size. */
  __atomic_store_n(&memory->size, p->length, __ATOMIC_SEQ_CST);
  if (atomic_load(&p->stopped)) __atomic_store_n(&memory->size, 0, __ATOMIC_SEQ_CST);
}

void wasm_rt_allocate_memory (wasm_rt_memory_t *memory, uint64_t pages, uint64_t most, bool is64, uint32_t page_size) {
  program *p = program_of(memory);
  uint64_t length = pages * page_size;
  p->reserved = length > RESERVED_FIRST ? length : RESERVED_FIRST;
  memory->data = reserve(p->reserved);
  if (memory->data == NULL) {
    p->reserved = 0;
    wasm_rt_trap(WASM_RT_TRAP_OOB);
  }
  memory->page_size = page_size;
  memory->max_pages = most;
  memory->is64 = is64;
  resize(p, memory, pages);
}

uint64_t wasm_rt_grow_memory (wasm_rt_memory_t *memory, uint64_t more) {
  program *p = program_of(memory);
  uint64_t before = memory->pages, pages = before + more;
  if (more > memory->max_pages || pages > memory->max_pages) return UINT64_MAX;
  uint64_t length = pages * WASM_DEFAULT_PAGE_SIZE;
  if (length > p->reserved) {
    size_t reserved = 2 * p->reserved > length ? 2 * p->reserved : length;
#if defined(__linux__)
    void *data = mremap(memory->data, p->reserved, reserved, MREMAP_MAYMOVE);
    if (data == MAP_FAILED) return UINT64_MAX;
#else
    uint8_t *data = reserve(reserved);
    if (data == NULL) return UINT64_MAX;
    /* The pages are shared until one of them is written. */
    if (vm_copy(mach_task_self(), (vm_address_t)memory->data, p->length, (vm_address_t)data) != KERN_SUCCESS)
      memcpy(data, memory->data, p->length);
    munmap(memory->data, p->reserved);
#endif
    memory->data = data;
    p->reserved = reserved;
  }
  resize(p, memory, pages);
  return before;
}

void wasm_rt_free_memory (wasm_rt_memory_t *memory) {
  program *p = program_of(memory);
  if (memory->data != NULL) munmap(memory->data, p->reserved);
  memory->data = NULL;
  p->length = p->reserved = 0;
}
