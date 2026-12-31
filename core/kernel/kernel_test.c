/* The rules of core/kernel/kernel.h, with threads for programs, as each boot
 * runs them. The main thread is the owner. */
#define _POSIX_C_SOURCE 200809L

#include "kernel.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EXPECT(what) expect(what, #what, __LINE__)
static void expect (bool holds, const char *what, int line) {
  if (holds) return;
  fprintf(stderr, "kernel: line %d: not so: %s\n", line, what);
  exit(1);
}

/* Copies up to `n` bytes at `end`, and answers as kernel_take() does. */
static int copy (int program, int end, uint8_t *bytes, uint32_t n) {
  int took = kernel_take(program, end, n);
  if (took <= 0) return took;
  uint32_t row = kernel_row(end, (uint32_t)took), rest = (uint32_t)took - row;
  if (end % 2 == 1) {
    memcpy(kernel_place(end), bytes, row);
    memcpy(kernel_first(end), bytes + row, rest);
  }
  else {
    memcpy(bytes, kernel_place(end), row);
    memcpy(bytes + row, kernel_first(end), rest);
  }
  kernel_done(program, end, (uint32_t)took);
  return took;
}

/* As copy(), but waits until it can. */
static int copies (int program, int end, uint8_t *bytes, uint32_t n) {
  for (;;) {
    int took = copy(program, end, bytes, n);
    if (took != KERNEL_AGAIN) return took;
    kernel_wait(program, &end, 1, -1);
  }
}

static void ends (int program) {
  while (kernel_end(program) == KERNEL_AGAIN) {}
}

static pthread_t run (void *(*does)(void *), void *with) {
  pthread_t thread;
  EXPECT(pthread_create(&thread, NULL, does, with) == 0);
  return thread;
}

struct pair { int reader, writer, pipe; };

/* A pipe between two new programs. */
static struct pair pair (void) {
  struct pair p = { kernel_start(), kernel_start(), kernel_pipe() };
  EXPECT(p.reader >= 0 && p.writer >= 0 && p.pipe >= 0);
  EXPECT(kernel_hold(p.reader, KERNEL_READS(p.pipe)) == 0);
  EXPECT(kernel_hold(p.writer, KERNEL_WRITES(p.pipe)) == 0);
  return p;
}

static void test_ends_of_a_pipe (void) {
  struct pair p = pair();
  int reads = KERNEL_READS(p.pipe), writes = KERNEL_WRITES(p.pipe);
  static uint8_t bytes[KERNEL_ROOM + 1];
  EXPECT(copy(p.reader, reads, bytes, 10) == KERNEL_AGAIN);
  EXPECT(copy(p.reader, writes, bytes, 1) == KERNEL_BAD_END);
  EXPECT(copy(p.writer, writes, bytes, 0) == 0);
  EXPECT(copy(p.writer, writes, bytes, sizeof bytes) == KERNEL_ROOM);
  EXPECT(copy(p.writer, writes, bytes, 1) == KERNEL_AGAIN);
  EXPECT(copy(p.reader, reads, bytes, KERNEL_WHOLE - 1) == KERNEL_WHOLE - 1);
  /* A small write goes in whole, and a pipe with less room is not ready. */
  EXPECT(kernel_ready(p.writer, writes) == KERNEL_AGAIN);
  EXPECT(copy(p.writer, writes, bytes, KERNEL_WHOLE) == KERNEL_AGAIN);
  EXPECT(copy(p.writer, writes, bytes, KERNEL_WHOLE + 1) == KERNEL_WHOLE - 1);
  EXPECT(kernel_drop(p.writer, writes) == 0);
  EXPECT(kernel_drop(p.writer, writes) == KERNEL_BAD_END);
  EXPECT(kernel_ready(p.reader, reads) == 0);
  EXPECT(copy(p.reader, reads, bytes, sizeof bytes) == KERNEL_ROOM);
  EXPECT(copy(p.reader, reads, bytes, 1) == 0);
  ends(p.reader);
  ends(p.writer);

  p = pair();
  writes = KERNEL_WRITES(p.pipe);
  ends(p.reader);
  EXPECT(kernel_ready(p.writer, writes) == 0);
  EXPECT(copy(p.writer, writes, bytes, 1) == KERNEL_NO_READER);
  ends(p.writer);
}

static void test_all_places_come_back (void) {
  for (int round = 0; round < 3; round++) {
    int programs[KERNEL_PROGRAMS], pipes[KERNEL_PIPES];
    for (int i = 0; i < KERNEL_PROGRAMS; i++) EXPECT((programs[i] = kernel_start()) >= 0);
    EXPECT(kernel_start() == KERNEL_AGAIN);
    for (int i = 0; i < KERNEL_PIPES; i++) {
      EXPECT((pipes[i] = kernel_pipe()) >= 0);
      EXPECT(kernel_hold(programs[i % KERNEL_PROGRAMS], KERNEL_READS(pipes[i])) == 0);
    }
    EXPECT(kernel_pipe() == KERNEL_AGAIN);
    for (int i = 0; i < KERNEL_PROGRAMS; i++) ends(programs[i]);
  }
  int program = kernel_start();
  EXPECT(kernel_hold(program, KERNEL_READS(0)) == KERNEL_BAD_END);
  ends(program);
}

/* An ended program reaches nothing of the one that has its place and its pipe. */
static void test_an_ended_program_gets_in_no_more (void) {
  struct pair old = pair();
  int writes = KERNEL_WRITES(old.pipe);
  EXPECT(kernel_take(old.writer, writes, 1) == 1);
  /* It is inside: it stays there, and the next copy is refused. */
  EXPECT(kernel_end(old.writer) == KERNEL_AGAIN);
  EXPECT(kernel_end(old.writer) == KERNEL_AGAIN);
  *kernel_place(writes) = 'x';
  kernel_done(old.writer, writes, 1);
  EXPECT(kernel_take(old.writer, writes, 1) == KERNEL_ENDED);
  EXPECT(kernel_end(old.writer) == 0);
  EXPECT(kernel_end(old.writer) == 0);
  uint8_t byte = 0;
  int reads = KERNEL_READS(old.pipe);
  EXPECT(copy(old.reader, reads, &byte, 1) == 1 && byte == 'x');
  EXPECT(copy(old.reader, reads, &byte, 1) == 0);
  ends(old.reader);
  struct pair new = pair();
  EXPECT(new.pipe == old.pipe && new.writer != old.writer);
  EXPECT(kernel_take(old.writer, writes, 1) == KERNEL_ENDED);
  EXPECT(kernel_ready(old.writer, writes) == KERNEL_ENDED);
  EXPECT(kernel_hold(old.writer, writes) == KERNEL_ENDED && kernel_drop(old.writer, writes) == KERNEL_ENDED);
  EXPECT(kernel_end(old.writer) == 0);
  EXPECT(copy(new.writer, writes, &byte, 1) == 1);
  ends(new.reader);
  ends(new.writer);
}

/* A pipe of which one end is dropped stays that of the other's holder. */
static void test_a_pipe_has_one_owner (void) {
  struct pair p = pair();
  ends(p.writer);
  int other = kernel_pipe();
  EXPECT(other != p.pipe);
  EXPECT(kernel_hold(p.reader, KERNEL_READS(other)) == 0);
  ends(p.reader);
}

/* Two that hold one end take turns: the second waits, and is told. */
static void test_turns (void) {
  struct pair p = pair();
  int second = kernel_start(), reads = KERNEL_READS(p.pipe);
  EXPECT(kernel_hold(second, reads) == 0);
  uint8_t bytes[2] = {1, 2};
  EXPECT(copy(p.writer, KERNEL_WRITES(p.pipe), bytes, 2) == 2);
  EXPECT(kernel_take(p.reader, reads, 1) == 1);
  EXPECT(kernel_ready(second, reads) == KERNEL_AGAIN);
  EXPECT(kernel_take(second, reads, 1) == KERNEL_AGAIN);
  uint32_t was = atomic_load(kernel_stamp(second));
  kernel_done(p.reader, reads, 1);
  EXPECT(atomic_load(kernel_stamp(second)) != was);
  EXPECT(copy(second, reads, bytes, 2) == 1 && bytes[0] == 2);
  ends(p.reader);
  ends(p.writer);
  ends(second);
}

static _Atomic int step;

static void *writes_one (void *with) {
  const struct pair *p = with;
  uint8_t byte = 7;
  EXPECT(copy(p->writer, KERNEL_WRITES(p->pipe), &byte, 1) == 1);
  atomic_store(&step, 1);
  return NULL;
}

static void *reads_one (void *with) {
  const struct pair *p = with;
  uint8_t byte = 0;
  EXPECT(copies(p->reader, KERNEL_READS(p->pipe), &byte, 1) == 1 && byte == 7);
  EXPECT(copies(p->reader, KERNEL_READS(p->pipe), &byte, 1) == 0);
  return NULL;
}

/* The last byte before the end is read, however close the two are. */
static void test_the_last_byte (void) {
  for (int i = 0; i < 1000; i++) {
    struct pair p = pair();
    atomic_store(&step, 0);
    pthread_t reader = run(reads_one, &p), writer = run(writes_one, &p);
    while (atomic_load(&step) == 0) {}
    ends(p.writer);
    pthread_join(writer, NULL);
    pthread_join(reader, NULL);
    ends(p.reader);
  }
}

static void *is_busy (void *with) {
  const struct pair *p = with;
  uint8_t byte = 0;
  while (atomic_load(&step) == 0) {
    EXPECT(copy(p->writer, KERNEL_WRITES(p->pipe), &byte, 1) == 1);
    EXPECT(copy(p->writer, KERNEL_READS(p->pipe), &byte, 1) == 1);
  }
  return NULL;
}

/* The limit of a wait holds while another pipe of the program changes all the
 * time, which goes on until the wait is over. */
static void test_a_wait_has_one_limit (void) {
  struct pair p = pair();
  EXPECT(kernel_hold(p.writer, KERNEL_READS(p.pipe)) == 0);
  int quiet = kernel_pipe(), reads = KERNEL_READS(quiet);
  EXPECT(kernel_hold(p.reader, reads) == 0 && kernel_hold(p.writer, KERNEL_WRITES(quiet)) == 0);
  atomic_store(&step, 0);
  pthread_t busy = run(is_busy, &p);
  double began = kernel_host_now();
  EXPECT(kernel_wait(p.reader, &reads, 1, 20) == KERNEL_AGAIN);
  EXPECT(kernel_host_now() - began >= 20);
  EXPECT(kernel_wait(p.reader, &reads, 1, 0) == KERNEL_AGAIN);
  atomic_store(&step, 1);
  pthread_join(busy, NULL);
  ends(p.reader);
  ends(p.writer);
}

static void *waits (void *with) {
  const struct pair *p = with;
  int reads = KERNEL_READS(p->pipe), count = atomic_exchange(&step, 1) == 2;
  EXPECT(kernel_wait(p->reader, &reads, count, -1) == KERNEL_ENDED);
  return NULL;
}

/* One that waits without a limit sees that it was ended. */
static void test_a_wait_ends_with_its_program (void) {
  for (int i = 0; i < 100; i++) {
    struct pair p = pair();
    /* Every fourth waits for no pipe. */
    atomic_store(&step, i % 4 == 3 ? 3 : 2);
    pthread_t thread = run(waits, &p);
    while (atomic_load(&step) != 1) {}
    /* Now and then it is blocked by then, and now and then it still looks. */
    if (i % 2 == 0) kernel_wait(p.writer, NULL, 0, 0.2);
    ends(p.reader);
    pthread_join(thread, NULL);
    ends(p.writer);
  }
}

/* What two writers write in records, each of which goes in whole. */
enum { RECORD = 100, RECORDS = 40000 };

struct writer { int program, end; uint8_t mark; };

static void *writes_records (void *with) {
  const struct writer *w = with;
  uint8_t record[RECORD];
  memset(record, w->mark, sizeof record);
  for (int i = 0; i < RECORDS; i++) EXPECT(copies(w->program, w->end, record, RECORD) == RECORD);
  return NULL;
}

static void test_records_stay_whole (void) {
  struct pair p = pair();
  struct writer both[2] = { { p.writer, KERNEL_WRITES(p.pipe), 1 }, { kernel_start(), KERNEL_WRITES(p.pipe), 2 } };
  EXPECT(kernel_hold(both[1].program, both[1].end) == 0);
  pthread_t threads[2] = { run(writes_records, &both[0]), run(writes_records, &both[1]) };
  long had[3] = {0};
  uint8_t bytes[RECORD * 300];
  /* Parts of a record come where the reader stops, never where a writer did. */
  uint32_t place = 0;
  uint8_t mark = 0;
  for (long left = 2L * RECORDS * RECORD; left > 0;) {
    int n = copies(p.reader, KERNEL_READS(p.pipe), bytes, (uint32_t)(1 + left % (long)sizeof bytes));
    EXPECT(n > 0);
    left -= n;
    for (int i = 0; i < n; i++, place = (place + 1) % RECORD) {
      if (place == 0) mark = bytes[i];
      EXPECT(mark == 1 || mark == 2);
      EXPECT(bytes[i] == mark);
      had[mark]++;
    }
  }
  EXPECT(had[1] == had[2]);
  for (int i = 0; i < 2; i++) {
    pthread_join(threads[i], NULL);
    ends(both[i].program);
  }
  uint8_t byte;
  EXPECT(copy(p.reader, KERNEL_READS(p.pipe), &byte, 1) == 0);
  ends(p.reader);
}

static void *writes_until_ended (void *with) {
  const struct writer *w = with;
  uint8_t record[RECORD];
  memset(record, w->mark, sizeof record);
  int n;
  while ((n = copies(w->program, w->end, record, RECORD)) == RECORD) {}
  EXPECT(n == KERNEL_ENDED);
  /* It goes on, as a stopped worker of a browser does for a while. */
  for (int i = 0; i < 2000; i++) EXPECT(copy(w->program, w->end, record, RECORD) == KERNEL_ENDED);
  return NULL;
}

/* A program is ended at any moment. What it wrote is whole and has an end, and
 * the next one gets its place and its pipe while the first goes on. */
static void test_a_stop_at_any_moment (void) {
  struct writer writers[2];
  pthread_t threads[2];
  static uint8_t bytes[KERNEL_ROOM];
  unsigned random = 1;
  for (int i = 0; i < 1000; i++) {
    struct writer *w = &writers[i % 2];
    if (i >= 2) pthread_join(threads[i % 2], NULL);
    struct pair p = pair();
    *w = (struct writer){ p.writer, KERNEL_WRITES(p.pipe), (uint8_t)(1 + i % 250) };
    threads[i % 2] = run(writes_until_ended, w);
    random = random * 1103515245 + 12345;
    int looks = (int)(random >> 16) % 2000;
    for (bool ended = false;;) {
      int n = copy(p.reader, KERNEL_READS(p.pipe), bytes, sizeof bytes);
      /* After the end of the writer there is no more to wait for. */
      EXPECT(n != KERNEL_AGAIN || !ended);
      if (!ended && looks-- <= 0) {
        ends(p.writer);
        ended = true;
      }
      if (n == 0) break;
      EXPECT(n == KERNEL_AGAIN || (n > 0 && n % RECORD == 0));
      for (int k = 0; k < n; k++) EXPECT(bytes[k] == w->mark);
    }
    ends(p.reader);
  }
  for (int i = 0; i < 2; i++) pthread_join(threads[i], NULL);
}

static void *reads_bytes (void *with) {
  const struct writer *r = with;
  uint8_t bytes[50];
  long had = 0;
  int n;
  /* It asks all the time, as what goes wrong is between two looks. */
  while ((n = copy(r->program, r->end, bytes, sizeof bytes)) > 0 || n == KERNEL_AGAIN) had += n > 0 ? n : 0;
  EXPECT(n == 0);
  return (void *)had;
}

/* While others read and write, one that reads never takes what they do for an
 * end or a fault, and each byte goes to one of them. */
static void test_three_readers (void) {
  enum { TIMES = 1000000 };
  struct pair p = pair();
  struct writer readers[3];
  pthread_t threads[3];
  for (int i = 0; i < 3; i++) {
    readers[i] = (struct writer){ i == 0 ? p.reader : kernel_start(), KERNEL_READS(p.pipe), 0 };
    EXPECT(kernel_hold(readers[i].program, readers[i].end) == 0);
  }
  for (int i = 0; i < 3; i++) threads[i] = run(reads_bytes, &readers[i]);
  uint8_t bytes[50] = {0};
  for (int i = 0; i < TIMES;) {
    int n = copy(p.writer, KERNEL_WRITES(p.pipe), bytes, sizeof bytes);
    EXPECT(n == KERNEL_AGAIN || n == sizeof bytes);
    i += n > 0;
  }
  ends(p.writer);
  long had = 0;
  for (int i = 0; i < 3; i++) {
    void *one;
    pthread_join(threads[i], &one);
    had += (long)one;
    ends(readers[i].program);
  }
  EXPECT(had == (long)TIMES * (long)sizeof bytes);
}

static void *waits_at_a_lost_end (void *with) {
  const struct pair *p = with;
  int reads = KERNEL_READS(p->pipe);
  atomic_store(&step, 1);
  EXPECT(kernel_wait(p->reader, &reads, 1, -1) == 0);
  EXPECT(kernel_take(p->reader, reads, 1) == KERNEL_BAD_END);
  return NULL;
}

/* One that waits at an end is told that it lost it, though another has it too. */
static void test_a_wait_ends_with_its_end (void) {
  struct pair p = pair();
  int second = kernel_start();
  EXPECT(kernel_hold(second, KERNEL_READS(p.pipe)) == 0);
  atomic_store(&step, 0);
  pthread_t thread = run(waits_at_a_lost_end, &p);
  while (atomic_load(&step) != 1) {}
  kernel_wait(p.writer, NULL, 0, 5);
  EXPECT(kernel_drop(p.reader, KERNEL_READS(p.pipe)) == 0);
  pthread_join(thread, NULL);
  ends(p.reader);
  ends(second);
  ends(p.writer);
}

int main (void) {
  /* A wake that is lost is a wait for good here, as PART_MS is longer. */
  alarm(120);
  test_ends_of_a_pipe();
  test_all_places_come_back();
  test_an_ended_program_gets_in_no_more();
  test_a_pipe_has_one_owner();
  test_turns();
  test_the_last_byte();
  test_a_wait_has_one_limit();
  test_a_wait_ends_with_its_program();
  test_a_wait_ends_with_its_end();
  test_records_stay_whole();
  test_three_readers();
  test_a_stop_at_any_moment();
  puts("kernel: PASS (ends, places, the gate, turns, the last byte, waits, whole records, three readers, stops)");
  return 0;
}
