/* The state of a machine's programs and pipes, and the calls that change it,
 * none of which waits (core/kernel/kernel.h). It uses no library, so that it is
 * the same in a page and in an app. */

#include "kernel.h"

#include <stddef.h>

/* A program's number is its place in `programs`, and above that how many
 * programs had the place before it. */
enum { PLACE_BITS = 6, TIMES = 1 << 24 };
_Static_assert(KERNEL_PROGRAMS == 1 << PLACE_BITS, "a place has PLACE_BITS bits");

/* The gate: these two bits, and above them which program has the place. */
enum { INSIDE = 1, ENDING = 2, GATE_BITS = 2 };

/* The gate and the stamp of each program have a cache line of their own, of
 * 128 bytes on Apple's processors. An ARM processor without atomic
 * instructions begins a change again if the line was changed meanwhile: with
 * one line for all, programs that asked all the time let nobody go on. */
enum { LINE = 128 };

struct program {
  _Alignas(LINE) _Atomic uint32_t gate;
  _Alignas(LINE) _Atomic uint32_t stamp;
  _Atomic uint32_t rests;
  /* The owner's: whether a program has the place, and how many had it. */
  bool used;
  uint32_t times;
};

struct pipe {
  /* How many bytes were ever read and written, modulo 2^32. */
  _Atomic uint32_t moved[2];
  /* Who copies at each end: a program's number and 1 more, or 0. */
  _Atomic uint32_t turn[2];
  /* A bit for the place of each program that holds the end. Only the owner
   * changes them. */
  _Atomic uint64_t holders[2];
  /* The owner's. */
  bool used;
  uint8_t bytes[KERNEL_ROOM];
};

enum { READS = 0, WRITES = 1 };

static struct program programs[KERNEL_PROGRAMS];
static struct pipe pipes[KERNEL_PIPES];

static struct program *program_of (int program) { return &programs[program & (KERNEL_PROGRAMS - 1)]; }
static uint64_t bit_of (int program) { return (uint64_t)1 << (program & (KERNEL_PROGRAMS - 1)); }
/* The gate of `program` while it is outside. */
static uint32_t outside (int program) { return ((uint32_t)program >> PLACE_BITS) << GATE_BITS; }

/* Whether `program` has its place, for the owner. */
static bool is_there (int program) {
  const struct program *p = program_of(program);
  return program >= 0 && p->used && p->times == (uint32_t)program >> PLACE_BITS;
}

static bool enter (int program) {
  uint32_t was = outside(program);
  return program >= 0 && atomic_compare_exchange_strong(&program_of(program)->gate, &was, was | INSIDE);
}

static void leave (int program) { atomic_fetch_sub(&program_of(program)->gate, INSIDE); }

static void tell_place (int place) {
  struct program *p = &programs[place];
  atomic_fetch_add(&p->stamp, 1);
  if (atomic_load(&p->rests) != 0) kernel_host_wake(&p->stamp);
}

/* Tells each program that holds an end of `p` that it changed. */
static void tell (const struct pipe *p) {
  uint64_t who = atomic_load(&p->holders[READS]) | atomic_load(&p->holders[WRITES]);
  for (; who != 0; who &= who - 1) tell_place(__builtin_ctzll(who));
}

int kernel_start (void) {
  for (int place = 0; place < KERNEL_PROGRAMS; place++) {
    struct program *p = &programs[place];
    if (p->used) continue;
    p->used = true;
    p->times = (p->times + 1) % TIMES;
    int program = (int)(p->times << PLACE_BITS) | place;
    atomic_store(&p->rests, 0);
    atomic_store(&p->gate, outside(program));
    return program;
  }
  return KERNEL_AGAIN;
}

static bool is_end (int end) { return end >= 0 && end < KERNEL_PIPES * 2 && pipes[end / 2].used; }

/* Takes the end `side` of `p` from the holder `bit`. */
static void drop (struct pipe *p, int side, uint64_t bit) {
  uint64_t left = atomic_load(&p->holders[side]) & ~bit;
  atomic_store(&p->holders[side], left);
  if (left != 0) return;
  if (atomic_load(&p->holders[1 - side]) == 0) p->used = false;
  else tell(p);
}

int kernel_end (int program) {
  if (!is_there(program)) return 0;
  struct program *p = program_of(program);
  uint32_t gate = atomic_fetch_or(&p->gate, ENDING);
  /* One that waits is to see that it was ended. */
  if ((gate & ENDING) == 0) tell_place(program & (KERNEL_PROGRAMS - 1));
  if ((gate & INSIDE) != 0) return KERNEL_AGAIN;
  for (int i = 0; i < KERNEL_PIPES; i++) {
    for (int side = READS; side <= WRITES; side++)
      if ((atomic_load(&pipes[i].holders[side]) & bit_of(program)) != 0) drop(&pipes[i], side, bit_of(program));
  }
  p->used = false;
  return 0;
}

int kernel_pipe (void) {
  for (int i = 0; i < KERNEL_PIPES; i++) {
    struct pipe *p = &pipes[i];
    if (p->used) continue;
    p->used = true;
    atomic_store(&p->moved[READS], 0);
    atomic_store(&p->moved[WRITES], 0);
    return i;
  }
  return KERNEL_AGAIN;
}

int kernel_hold (int program, int end) {
  if (!is_there(program)) return KERNEL_ENDED;
  if (!is_end(end)) return KERNEL_BAD_END;
  atomic_fetch_or(&pipes[end / 2].holders[end % 2], bit_of(program));
  return 0;
}

int kernel_drop (int program, int end) {
  if (!is_there(program)) return KERNEL_ENDED;
  if (!is_end(end)) return KERNEL_BAD_END;
  struct pipe *p = &pipes[end / 2];
  if ((atomic_load(&p->holders[end % 2]) & bit_of(program)) == 0) return KERNEL_BAD_END;
  drop(p, end % 2, bit_of(program));
  /* One that waits at the end is to see that it has it no more. */
  tell_place(program & (KERNEL_PROGRAMS - 1));
  return 0;
}

/* Returns how many bytes can be read or written at an end of `p`; 0 if all is
 * read and nobody writes, KERNEL_NO_READER, or KERNEL_AGAIN. */
static int there (const struct pipe *p, int side) {
  /* The holders before the bytes: what the last writer wrote before it let go
   * is seen by who sees that it did. */
  bool others = atomic_load(&p->holders[1 - side]) != 0;
  /* What was read first, as others may copy meanwhile: the other way round, more could be read than was written. */
  uint32_t read = atomic_load(&p->moved[READS]), full = atomic_load(&p->moved[WRITES]) - read;
  if (side == WRITES) {
    if (!others) return KERNEL_NO_READER;
    return full < KERNEL_ROOM ? (int)(KERNEL_ROOM - full) : KERNEL_AGAIN;
  }
  if (full > 0) return (int)full;
  return others ? KERNEL_AGAIN : 0;
}

/* As there(), for a take of `most` bytes. */
static int takes (const struct pipe *p, int side, uint32_t most) {
  int n = there(p, side);
  if (n <= 0) return n;
  if ((uint32_t)n >= most) return (int)most;
  return side == WRITES && most <= KERNEL_WHOLE ? KERNEL_AGAIN : n;
}

/* Returns whether the program, which is inside, holds `end`. */
static bool holds (int program, int end) {
  return end >= 0 && end < KERNEL_PIPES * 2 && (atomic_load(&pipes[end / 2].holders[end % 2]) & bit_of(program)) != 0;
}

int kernel_take (int program, int end, uint32_t most) {
  if (!enter(program)) return KERNEL_ENDED;
  if (!holds(program, end)) {
    leave(program);
    return KERNEL_BAD_END;
  }
  struct pipe *p = &pipes[end / 2];
  int side = end % 2, n = most == 0 ? 0 : takes(p, side, most);
  if (n > 0) {
    uint32_t nobody = 0;
    if (!atomic_compare_exchange_strong(&p->turn[side], &nobody, (uint32_t)program + 1)) n = KERNEL_AGAIN;
    else {
      /* Another may have copied since. */
      n = takes(p, side, most);
      if (n > 0) return n;
      atomic_store(&p->turn[side], 0);
      /* One that saw the turn taken may wait for it. */
      tell(p);
    }
  }
  leave(program);
  return n;
}

static uint32_t at_of (int end) { return atomic_load(&pipes[end / 2].moved[end % 2]) % KERNEL_ROOM; }

uint8_t *kernel_first (int end) { return pipes[end / 2].bytes; }
uint8_t *kernel_place (int end) { return pipes[end / 2].bytes + at_of(end); }
uint32_t kernel_row (int end, uint32_t n) {
  uint32_t row = KERNEL_ROOM - at_of(end);
  return n < row ? n : row;
}

void kernel_done (int program, int end, uint32_t n) {
  struct pipe *p = &pipes[end / 2];
  atomic_fetch_add(&p->moved[end % 2], n);
  atomic_store(&p->turn[end % 2], 0);
  tell(p);
  leave(program);
}

int kernel_ready (int program, int end) {
  if (!enter(program)) return KERNEL_ENDED;
  /* A take at an end that it does not hold says so at once. */
  bool ready = true;
  if (holds(program, end)) {
    const struct pipe *p = &pipes[end / 2];
    int side = end % 2, n = there(p, side);
    if (n == KERNEL_AGAIN || (n > 0 && atomic_load(&p->turn[side]) != 0)) ready = false;
    else if (side == WRITES && n >= 0 && n < KERNEL_WHOLE) ready = false;
  }
  leave(program);
  return ready ? 0 : KERNEL_AGAIN;
}

_Atomic uint32_t *kernel_stamp (int program) { return &program_of(program)->stamp; }
/* Inside, as another program may have the place once this one was ended. */
void kernel_rest (int program, bool rests) {
  if (!enter(program)) return;
  atomic_store(&program_of(program)->rests, rests);
  leave(program);
}
