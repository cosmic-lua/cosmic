/*
 * The kernel of a machine: pipes between programs that are web workers of a
 * page or threads of an app, from one source for all of them.
 *
 * One loop owns the state. Only that loop, the owner, makes and ends programs
 * and pipes, and says who holds which end. The programs share the bytes of the
 * pipes, how far each was read and written, and a gate, and copy bytes with no
 * help of the owner.
 *
 * The gate has a word for each program. A program is inside while it copies,
 * and leaves by itself: no program is ever stopped there. One that was ended
 * gets in no more, even if its thread or worker goes on for a while, as a
 * browser lets it do for two seconds.
 *
 * Nothing here waits. A call that would have to answers KERNEL_AGAIN, and
 * kernel_wait() of core/kernel/wait.c waits for the programs that may.
 */
#ifndef COSMIC_KERNEL_H
#define COSMIC_KERNEL_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

enum {
  /* TODO: more programs at a time than one word has bits, once the machines
   * of a page or an app run on this kernel. */
  KERNEL_PROGRAMS = 64,
  KERNEL_PIPES = 256,
  /* How many bytes a pipe holds, and up to how many a write goes in whole. */
  KERNEL_ROOM = 65536,
  KERNEL_WHOLE = 4096,
};

/* What a call answers in place of a number that is 0 or more. */
enum {
  KERNEL_AGAIN = -1,  /* not now, or nothing is free */
  KERNEL_ENDED = -2,  /* the program was ended */
  KERNEL_BAD_END = -3, /* the program does not hold that end */
  KERNEL_NO_READER = -4,
};

/* The ends of the pipe `pipe`: where it is read, and where it is written. */
#define KERNEL_READS(pipe) ((pipe) * 2)
#define KERNEL_WRITES(pipe) ((pipe) * 2 + 1)

/* For the owner alone. */

/* Returns the number of a new program, which holds no end, or KERNEL_AGAIN if
 * there are KERNEL_PROGRAMS already. None of the last 16 million at its
 * place had that number. */
int kernel_start (void);
/* Ends a program and drops its ends. Returns KERNEL_AGAIN if it is copying
 * now: then it gets in no more, and the owner asks again. Returns 0 once it
 * is gone, for one that was gone before too. */
int kernel_end (int program);
/* Returns the number of a new pipe, or KERNEL_AGAIN if there are KERNEL_PIPES.
 * It is there until its last holder drops it. */
int kernel_pipe (void);
/* Give a program an end, and take it away. The program is not to copy at that
 * end meanwhile. They return 0, KERNEL_ENDED, or KERNEL_BAD_END for an end of
 * no pipe or one that it does not hold. */
int kernel_hold (int program, int end);
int kernel_drop (int program, int end);

/* For a program, on its own thread. */

/* Begins to copy at `end`: returns how many bytes, at most `most`, and the
 * program is inside until kernel_done(). Returns 0 at the end of what is read,
 * or for a `most` of 0, or one of the answers above: then it is not inside. A
 * write of up to KERNEL_WHOLE bytes is taken whole or not at all. */
int kernel_take (int program, int end, uint32_t most);
/* Where the bytes of a take lie: the first kernel_row() of `n` at
 * kernel_place(), and the rest at kernel_first(). */
uint8_t *kernel_place (int end);
uint32_t kernel_row (int end, uint32_t n);
uint8_t *kernel_first (int end);
/* Ends the copy, of which `n` bytes count. */
void kernel_done (int program, int end, uint32_t n);
/* Returns 0 if a take at `end` would not answer KERNEL_AGAIN, or KERNEL_AGAIN
 * or KERNEL_ENDED. An end that can be written has room for KERNEL_WHOLE bytes. */
int kernel_ready (int program, int end);
/* The word that changes at each change of a pipe that the program holds, and
 * as it is ended. While `rests`, the host is asked to wake who waits for it. */
_Atomic uint32_t *kernel_stamp (int program);
void kernel_rest (int program, bool rests);
/* Waits up to `ms` milliseconds until one of `count` ends is ready, without a
 * limit if `ms` is negative. Returns its index, KERNEL_AGAIN or KERNEL_ENDED. */
int kernel_wait (int program, const int *ends, int count, double ms);

/* What the host gives. */

/* Wakes each thread that is blocked at `at`. */
#ifdef __wasm__
__attribute__((import_module("env"), import_name("kernel_host_wake")))
#endif
void kernel_host_wake (_Atomic uint32_t *at);
/* Blocks this thread if `*at` is `was`, until a wake or for `ms` milliseconds,
 * without a limit if `ms` is negative. It may return early. */
void kernel_host_block (_Atomic uint32_t *at, uint32_t was, double ms);
/* Milliseconds of a clock that only goes forward. */
double kernel_host_now (void);

#endif
