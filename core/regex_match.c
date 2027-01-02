/* The matcher of the regex engine: a program run over a subject. */

#include "regex_program.h"

#include <string.h>

#include "bytes.h"

/* The threads a match steps between two questions whether to stop: under a
 * millisecond of work. */
#define LOOK_THREADS 65536

static bool class_has (const struct program *p, u32 index, u32 cp) {
  const struct cls *k = &p->cls[index];
  if (cp < 128) return ((k->ascii[cp >> 5] >> (cp & 31)) & 1u) != 0;
  size_t lo = 0, hi = k->count;
  const struct range *ranges = p->range + k->first;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (cp < ranges[mid].lo) {
      hi = mid;
    } else if (cp > ranges[mid].hi) {
      lo = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

static bool is_word_byte (unsigned char ch) {
  return (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') ||
         (ch >= 'a' && ch <= 'z') || ch == '_';
}

/* Whether the character of `s` that ends at offset `pos` is in the class
 * `index`; a byte that is no character's is not. */
static bool class_has_before (const struct program *p, u32 index, const unsigned char *s,
                              size_t pos) {
  if (pos > 0 && s[pos - 1] < 0x80) return class_has(p, index, s[pos - 1]);
  for (size_t width = 2; width <= 4 && width <= pos; width++) {
    u32 cp;
    if (cosmic_utf8_decode(s + pos - width, width, &cp) == width) return class_has(p, index, cp);
  }
  return false;
}

static bool assertion_holds (const struct program *p, const struct inst *in,
                             const unsigned char *s, size_t n, size_t pos) {
  switch (in->x) {
    case ASSERT_BEGIN_TEXT: return pos == 0;
    case ASSERT_END_TEXT: return pos == n;
    case ASSERT_BEGIN_LINE: return pos == 0 || s[pos - 1] == '\n';
    case ASSERT_END_LINE: return pos == n || s[pos] == '\n';
    case ASSERT_WORD_UNICODE:
    case ASSERT_NOT_WORD_UNICODE: {
      u32 cp = REPLACEMENT_CHAR;
      if (pos < n) (void)subject_char(s + pos, n - pos, &cp);
      bool edge = class_has_before(p, in->y, s, pos) != class_has(p, in->y, cp);
      return edge == (in->x == ASSERT_WORD_UNICODE);
    }
    default: {
      bool before = pos > 0 && is_word_byte(s[pos - 1]);
      bool after = pos < n && is_word_byte(s[pos]);
      return (before != after) == (in->x == ASSERT_WORD);
    }
  }
}

/* Copies the `nslots` capture offsets of a thread. A pattern without
 * groups has two, the match's own: copied here, not by a call to memcpy,
 * which a short match pays at each step of each thread. */
static inline void copy_slots (int32_t *to, const int32_t *from, u32 nslots) {
  if (nslots == 2) {
    to[0] = from[0];
    to[1] = from[1];
  } else {
    memcpy(to, from, nslots * sizeof *to);
  }
}

/* Adds the threads that the instruction `pc` leads to, in the priority
 * order of the program, to the list, as at offset `pos`. `level` is how
 * many of the turns (see TURN) that `pc` is within have read a character: a
 * turn within another has read none unless the outer one has too, so one
 * number says which have. What a way through the program leads to depends on
 * the instruction and the level, and each instruction that reads a character
 * ends the way, so each pair of them is entered once per list (`stamp`), and
 * such an instruction once, by the highest-priority way to it.
 * `sc->current` holds the capture offsets of the thread being added; a SAVE
 * changes one and a frame of `sc->stack` restores it. */
static void add_thread (const struct program *p, struct scratch *sc,
                        struct thread_list *list, u32 stamp, u32 pc, u32 level,
                        const unsigned char *s, size_t n, size_t pos, u32 nslots) {
  size_t sp = 0;
  u32 i = pc;
  for (;;) {
    const struct inst *in = &p->inst[i];
    if (in->op <= OP_CLASS || in->op == OP_MATCH) {
      if (sc->mark[i] != stamp) {
        sc->mark[i] = stamp;
        list->pc[list->count] = i;
        if (nslots > 0) {
          copy_slots(list->caps + (size_t)list->count * nslots, sc->current, nslots);
        }
        list->count++;
      }
    } else {
      u32 *mark = &sc->mark[(size_t)level * p->ninst + i];
      if (*mark != stamp) {
        *mark = stamp;
        switch (in->op) {
          case OP_JUMP: i = in->x; continue;
          case OP_SPLIT:
          sc->stack[sp].pc = in->y;
          sc->stack[sp].level = level;
          sc->stack[sp].slot = -1;
          sp++;
          i = in->x;
          continue;
          case OP_SAVE:
          if (in->x < nslots) {
            sc->stack[sp].slot = (int32_t)in->x;
            sc->stack[sp].old = sc->current[in->x];
            sp++;
            sc->current[in->x] = (int32_t)pos;
          }
          i++;
          continue;
          case OP_TURN:
          if (level < in->y) {
            i = in->x;
          } else {
            level = in->y - 1;
            i++;
          }
          continue;
          default:
          if (assertion_holds(p, in, s, n, pos)) {
            i++;
            continue;
          }
          break;
        }
      }
    }
    /* This way has ended: the next is the last put off. */
    for (;;) {
      if (sp == 0) return;
      const struct frame *f = &sc->stack[--sp];
      if (f->slot < 0) {
        i = f->pc;
        level = f->level;
        break;
      }
      sc->current[f->slot] = f->old;
    }
  }
}

/* Whether the text at `at` goes on with the literal of `nd`; the bytes
 * up to its length must be readable. */
static inline bool needle_here (const struct needle *nd, const unsigned char *at) {
  const struct literal *l = &nd->literal;
  if (!nd->folded) return memcmp(at, l->bytes, l->length) == 0;
  for (u32 i = 0; i < l->length; i++) {
    if ((at[i] | l->fold[i]) != l->bytes[i]) return false;
  }
  return true;
}

/* The first offset at or after `pos` where `s` goes on with the literal of
 * `nd` (1 or more bytes), or `n`. A step tests 32 offsets at once for the
 * literal's two rarest bytes at their places in it, and compares the whole
 * literal only where both are there. */
static size_t needle_at (const struct needle *nd, const unsigned char *s, size_t n,
                         size_t pos) {
  const struct literal *l = &nd->literal;
  size_t length = l->length;
  if (pos > n || n - pos < length) return n;
  if (nd->first) {
    while (n - pos >= length) {
      const unsigned char *at = (const unsigned char *)cosmic_find_byte(
          (const char *)s + pos, l->bytes[0], n - pos - length + 1);
      if (at == NULL) return n;
      pos = (size_t)(at - s);
      if (memcmp(at + 1, l->bytes + 1, length - 1) == 0) return pos;
      pos++;
    }
    return n;
  }
  /* The last offset the literal can start at; every offset of a step is
   * at most it, so each byte read is before `n`. */
  size_t last = n - length;
  u32 a = nd->a, b = nd->b;
  unsigned char byte_a = l->bytes[a], byte_b = l->bytes[b];
  unsigned char fold_a = l->fold[a], fold_b = l->fold[b];
  /* Two steps at once while neither holds both bytes: where the literal is
   * absent, as fast as a scan for one byte. */
  while (last + 1 - pos >= 64) {
    cosmic_bytes32 x0, y0, x1, y1;
    memcpy(&x0, s + pos + a, sizeof x0);
    memcpy(&y0, s + pos + b, sizeof y0);
    memcpy(&x1, s + pos + 32 + a, sizeof x1);
    memcpy(&y1, s + pos + 32 + b, sizeof y1);
    cosmic_bytes32 hit = ((cosmic_bytes32)((x0 | fold_a) == byte_a) &
                          (cosmic_bytes32)((y0 | fold_b) == byte_b)) |
                         ((cosmic_bytes32)((x1 | fold_a) == byte_a) &
                          (cosmic_bytes32)((y1 | fold_b) == byte_b));
    if (__builtin_reduce_or(hit) != 0) break;
    pos += 64;
  }
  while (last + 1 - pos >= 32) {
    cosmic_bytes32 x, y;
    memcpy(&x, s + pos + a, sizeof x);
    memcpy(&y, s + pos + b, sizeof y);
    cosmic_bytes32 hit = (cosmic_bytes32)((x | fold_a) == byte_a) &
                         (cosmic_bytes32)((y | fold_b) == byte_b);
    if (__builtin_reduce_or(hit) != 0) {
      for (u32 k = 0; k < 32; k++) {
        if (hit[k] != 0 && needle_here(nd, s + pos + k)) return pos + k;
      }
    }
    pos += 32;
  }
  for (; pos <= last; pos++) {
    if ((s[pos + a] | fold_a) == byte_a && (s[pos + b] | fold_b) == byte_b &&
        needle_here(nd, s + pos)) {
      return pos;
    }
  }
  return n;
}

/* The start of the line that holds offset `at`, but not before `floor`. */
static size_t line_start (const unsigned char *s, size_t floor, size_t at) {
  while (at > floor && s[at - 1] != '\n') at--;
  return at;
}

/* The first offset at or after `pos` whose byte `st->stop` marks, or `n`. */
static size_t table_at (const struct start *st, const unsigned char *s, size_t n,
                        size_t pos) {
  if (st->nranges > 0) {
    while (n - pos >= 32) {
      cosmic_bytes32 x, hit = {0};
      memcpy(&x, s + pos, sizeof x);
      for (u32 r = 0; r < st->nranges; r++) {
        hit |= (cosmic_bytes32)((cosmic_bytes32)(x - st->low[r]) <= st->span[r]);
      }
      if (__builtin_reduce_or(hit) != 0) break;
      pos += 32;
    }
  }
  while (pos < n && !st->stop[s[pos]]) pos++;
  return pos;
}

/* How many marks a match of `p` keeps: one for each instruction at each
 * level. */
static size_t mark_count (const struct program *p) {
  return ((size_t)p->levels + 1) * p->ninst;
}

/* A stamp no mark holds, for a new list. */
static u32 next_stamp (const struct program *p, struct scratch *sc) {
  if (++sc->stamp == 0) {
    memset(sc->mark, 0, mark_count(p) * sizeof *sc->mark);
    sc->stamp = 1;
  }
  return sc->stamp;
}

/* Moves `*pos` to the first offset at or after it where a match may start,
 * or returns false where there is none. `*need_pos` is where `need` is next:
 * the search finds it first, and this again once `*pos` is past it. */
static bool next_start (const struct start *st, const unsigned char *s, size_t n,
                        size_t *pos, size_t *need_pos) {
  if (st->anchored && *pos > 0) return false;
  /* Past the line `need` was last found on, a match starts on the
   * next line that holds it, at the earliest. Each byte is read once
   * by the scan and at most once going back to the line's start, which
   * the machine then reads from: the work stays linear. */
  if (st->line_local && *pos > *need_pos) {
    *need_pos = needle_at(&st->need, s, n, *pos);
    if (*need_pos >= n) return false;
    *pos = line_start(s, *pos, *need_pos);
  }
  switch (st->scan) {
    case SCAN_NONE: return true;
    case SCAN_EMPTY: return false;
    case SCAN_BYTE: {
      const unsigned char *at = *pos < n ? (const unsigned char *)cosmic_find_byte(
          (const char *)s + *pos, (int)st->byte, n - *pos) : NULL;
      *pos = at == NULL ? n : (size_t)(at - s);
      break;
    }
    case SCAN_PREFIX: *pos = needle_at(&st->prefix, s, n, *pos); break;
    default: *pos = table_at(st, s, n, *pos); break;
  }
  return *pos < n;
}

/* Whether the instruction of `e` reads the character `cp`. */
static inline bool edge_reads (const struct program *p, const struct edge *e, u32 cp) {
  if (cp < 128) return ((e->ascii[cp >> 5] >> (cp & 31)) & 1u) != 0;
  if (cp == NO_CHAR) return false;
  switch (e->op) {
    case OP_CHAR: return cp == e->x;
    case OP_CLASS: return class_has(p, e->x, cp);
    default: return true;
  }
}

/* Whether each ASSERT on the way of `e` holds at offset `pos`. */
static bool edge_holds (const struct program *p, const struct edge *e,
                        const unsigned char *s, size_t n, size_t pos) {
  if (!e->asserts) return true;
  for (u32 k = e->first; k < e->first + e->count; k++) {
    if (p->path[k].op == OP_ASSERT && !assertion_holds(p, &p->path[k], s, n, pos)) return false;
  }
  return true;
}

/* Writes `pos` into the slots below `nslots` that the way of `e` saves. */
static inline void edge_saves (const struct program *p, const struct edge *e,
                               int32_t *slots, size_t pos, u32 nslots) {
  for (u32 k = e->first; k < e->first + e->count; k++) {
    const struct inst *in = &p->path[k];
    if (in->op == OP_SAVE && in->x < nslots) slots[in->x] = (int32_t)pos;
  }
}

/* Whether a program of one way matches `s` at offset `pos`: as run says,
 * of a match that starts there. `*read` is where it stopped reading. */
static bool match_one_way (const struct program *p, struct scratch *sc,
                           const unsigned char *s, size_t n, size_t pos, u32 nslots,
                           size_t *read) {
  bool matched = false;
  u32 state = 0;
  for (u32 k = 0; k < nslots; k++) sc->current[k] = -1;
  for (;;) {
    u32 cp = NO_CHAR;
    size_t width = 0;
    if (pos < n) width = subject_char(s + pos, n - pos, &cp);
    const struct edge *e = p->edge + p->state[state].first;
    const struct edge *end = e + p->state[state].count;
    const struct edge *way = NULL;
    for (; e < end; e++) {
      if (e->op == OP_MATCH) {
        if (!edge_holds(p, e, s, n, pos)) continue;
        /* The edges after it have a lower priority than this match. */
        matched = true;
        if (nslots > 0) {
          copy_slots(sc->best, sc->current, nslots);
          edge_saves(p, e, sc->best, pos, nslots);
        }
        break;
      }
      if (way == NULL && edge_reads(p, e, cp) && edge_holds(p, e, s, n, pos)) way = e;
    }
    *read = pos;
    if (way == NULL || (matched && nslots == 0)) return matched;
    edge_saves(p, way, sc->current, pos, nslots);
    state = way->state;
    pos += width;
    if (way->loops) {
      while (pos < n) {
        width = subject_char(s + pos, n - pos, &cp);
        if (!edge_reads(p, way, cp)) break;
        pos += width;
      }
    }
  }
}

/* Searches `s` from offset `from` for the first match, of the earliest
 * start and of its alternatives the first the pattern lists. With `nslots`
 * zero it only says whether there is one; else it leaves the offsets of the
 * first `nslots` captures in `sc->best`. */
bool cosmic_regex_run (const struct program *p, struct scratch *sc,
                 const unsigned char *s, size_t n, size_t from, u32 nslots) {
  const struct start *st = &p->start;
  size_t pos = from;
  /* Where `need` is next, at or after `pos` while it is at most this. */
  size_t need_pos = 0;
  if (st->need.literal.length > 0) {
    need_pos = needle_at(&st->need, s, n, from);
    if (need_pos >= n) return false;
    if (st->line_local) pos = line_start(s, from, need_pos);
  }
  if (p->nstate > 0) {
    /* Each start that fails is read from again at the next, which could
     * take the square of the text's length (`a*b` over a run of `a`s): past
     * its bound the threads below, which read each byte once, go on. */
    size_t again = 0;
    do {
      if (!next_start(st, s, n, &pos, &need_pos)) return false;
      size_t read;
      if (match_one_way(p, sc, s, n, pos, nslots, &read)) return true;
      if (pos >= n) return false;
      again += read - pos;
      u32 skipped;
      pos += subject_char(s + pos, n - pos, &skipped);
    } while (again <= RETRY_SLACK + RETRY_RATE * (pos - from));
  }
  struct thread_list *now = &sc->list[0], *next = &sc->list[1];
  now->count = 0;
  bool matched = false;
  for (;;) {
    if (now->count == 0) {
      /* No thread is alive: the next match starts at the next offset
       * that can start one, which the start set finds. */
      if (matched || !next_start(st, s, n, &pos, &need_pos)) break;
      for (u32 k = 0; k < nslots; k++) sc->current[k] = -1;
      add_thread(p, sc, now, next_stamp(p, sc), 0, 0, s, n, pos, nslots);
    }
    u32 cp = NO_CHAR;
    size_t width = 0;
    if (pos < n) width = subject_char(s + pos, n - pos, &cp);
    next->count = 0;
    sc->stepped += now->count;
    if (sc->stepped >= LOOK_THREADS && sc->stopped != NULL) {
      sc->stepped = 0;
      sc->halted = sc->stopped(sc->asked);
      if (sc->halted) return false;
    }
    u32 stamp = next_stamp(p, sc);
    for (u32 i = 0; i < now->count; i++) {
      const struct inst *in = &p->inst[now->pc[i]];
      bool step = false;
      switch (in->op) {
        case OP_MATCH:
        if (nslots == 0) return true;
        copy_slots(sc->best, now->caps + (size_t)i * nslots, nslots);
        matched = true;
        break;
        case OP_CHAR: step = cp == in->x; break;
        case OP_ANY: step = cp != NO_CHAR && cp != '\n'; break;
        case OP_ANY_NEWLINE: step = cp != NO_CHAR; break;
        default: step = cp != NO_CHAR && class_has(p, in->x, cp); break;
      }
      if (matched && in->op == OP_MATCH) break;
      if (step) {
        if (nslots > 0) {
          copy_slots(sc->current, now->caps + (size_t)i * nslots, nslots);
        }
        add_thread(p, sc, next, stamp, now->pc[i] + 1, in->y, s, n, pos + width, nslots);
      }
    }
    if (pos >= n) break;
    pos += width;
    /* A thread is alive, so the start at the next offset joins them, after
     * them in priority, where a match can start with its byte; with none
     * alive the top of the loop starts it. */
    if (!matched && next->count > 0 && !(st->anchored && pos > 0) &&
        (st->scan == SCAN_NONE || (pos < n && st->stop[s[pos]]))) {
      for (u32 k = 0; k < nslots; k++) sc->current[k] = -1;
      add_thread(p, sc, next, stamp, 0, 0, s, n, pos, nslots);
    }
    struct thread_list *swap = now;
    now = next;
    next = swap;
  }
  return matched;
}

/* The bytes of a match's scratch memory for `p`. A list holds each
 * instruction at most once, and the stack of add_thread a frame for each
 * instruction it enters at each level, and one more. */
size_t cosmic_regex_scratch_bytes (const struct program *p) {
  u32 slots = 2 * (p->ngroups + 1);
  size_t ninst = p->ninst;
  return sizeof(struct scratch) + (mark_count(p) + 1) * sizeof(struct frame) +
         mark_count(p) * sizeof(u32) + 2 * (size_t)slots * sizeof(int32_t) +
         2 * (ninst * sizeof(u32) + ninst * slots * sizeof(int32_t));
}

/* Lays out the scratch memory for `p` in the block `sc` of scratch_bytes. */
void cosmic_regex_place_scratch (struct scratch *sc, const struct program *p) {
  u32 slots = 2 * (p->ngroups + 1);
  size_t ninst = p->ninst;
  memset(sc, 0, sizeof *sc);
  sc->nslots = slots;
  unsigned char *at = (unsigned char *)(sc + 1);
  sc->stack = (struct frame *)at;
  at += (mark_count(p) + 1) * sizeof(struct frame);
  sc->mark = (u32 *)at;
  memset(sc->mark, 0, mark_count(p) * sizeof(u32));
  at += mark_count(p) * sizeof(u32);
  sc->current = (int32_t *)at;
  at += slots * sizeof(int32_t);
  sc->best = (int32_t *)at;
  at += slots * sizeof(int32_t);
  for (int k = 0; k < 2; k++) {
    sc->list[k].pc = (u32 *)at;
    at += ninst * sizeof(u32);
    sc->list[k].caps = (int32_t *)at;
    at += ninst * slots * sizeof(int32_t);
  }
}
