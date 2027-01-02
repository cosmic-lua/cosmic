/* The compiler of the regex engine: a tree to a program, with what a
 * search reads to find where a match can start. */

#include "regex_compile.h"

#include <string.h>

#include "memory.h"

/* ---- emitting the program ---- */

static u32 put (struct compiler *c, u32 op, u32 x, u32 y) {
  u32 at = (u32)c->ncode++;
  c->code[at].op = op;
  c->code[at].x = x;
  c->code[at].y = y;
  return at;
}

static void emit (struct compiler *c, u32 index);

/* Emits the body of a repeat as a turn whose emptiness counts: where the
 * body can match empty, a TURN after it leaves the repeat if it did. The
 * place past the repeat is not known yet, so the TURNs are a chain through
 * their `x` fields, from `*turns`, until it is. */
static void emit_turn (struct compiler *c, u32 body, u32 *turns) {
  if (!c->nodes[body].nullable) {
    emit(c, body);
    return;
  }
  c->level++;
  if (c->level > c->levels) c->levels = c->level;
  emit(c, body);
  *turns = put(c, OP_TURN, *turns, c->level) + 1;
  c->level--;
}

/* The program of `body` repeated as `{min,max}`. A split puts the way
 * into the body first where the repeat is greedy, and the way past it first
 * where it is lazy. A bounded repeat is `min` copies and then `max - min`
 * optional ones, each of which skips the rest; the skips are a chain through
 * their `y` fields until the end is known. A turn that may end the repeat by
 * matching empty is one from the `min`th on that another could follow. */
static void emit_repeat (struct compiler *c, const struct node *n) {
  u32 min = n->min, max = n->max;
  if (max == 0) return;
  bool infinite = max == INFINITY_COUNT;
  u32 turns = 0;
  u32 plain = min > 0 && max > min ? min - 1 : min;
  for (u32 i = 0; i < plain; i++) emit(c, n->first);
  if (infinite) {
    /* `x*` is `(x+)?`: the first turn is split off, so that a loop has one
     * way back, after its body. */
    u32 split = min == 0 ? put(c, OP_SPLIT, 0, 0) : 0;
    u32 start = (u32)c->ncode;
    emit_turn(c, n->first, &turns);
    u32 past = (u32)c->ncode + 1;
    u32 x = n->greedy ? start : past, y = n->greedy ? past : start;
    put(c, OP_SPLIT, x, y);
    if (min == 0) {
      c->code[split].x = x;
      c->code[split].y = y;
    }
  } else {
    if (plain < min) emit_turn(c, n->first, &turns);
    u32 chain = 0;
    for (u32 i = min; i < max; i++) {
      u32 split = put(c, OP_SPLIT, 0, chain);
      chain = split + 1;
      c->code[split].x = split + 1;
      if (i + 1 < max) {
        emit_turn(c, n->first, &turns);
      } else {
        emit(c, n->first);
      }
    }
    u32 past = (u32)c->ncode;
    while (chain != 0) {
      u32 split = chain - 1;
      chain = c->code[split].y;
      if (n->greedy) {
        c->code[split].y = past;
      } else {
        c->code[split].y = split + 1;
        c->code[split].x = past;
      }
    }
  }
  while (turns != 0) {
    u32 turn = turns - 1;
    turns = c->code[turn].x;
    c->code[turn].x = (u32)c->ncode;
  }
}

static void emit (struct compiler *c, u32 index) {
  const struct node *n = &c->nodes[index];
  switch (n->type) {
    case NODE_EMPTY: break;
    case NODE_CHAR: put(c, OP_CHAR, n->value, c->level); break;
    case NODE_ANY: put(c, OP_ANY, 0, c->level); break;
    case NODE_ANY_NEWLINE: put(c, OP_ANY_NEWLINE, 0, c->level); break;
    case NODE_CLASS: put(c, OP_CLASS, n->value, c->level); break;
    case NODE_ASSERT: put(c, OP_ASSERT, n->value, c->word_class > 0 ? c->word_class - 1 : 0); break;
    case NODE_CAT:
    for (u32 child = n->first; child != 0; child = c->nodes[child].next) emit(c, child);
    break;
    case NODE_ALT: {
      u32 jumps = 0;
      for (u32 child = n->first; child != 0; child = c->nodes[child].next) {
        if (c->nodes[child].next == 0) {
          emit(c, child);
          break;
        }
        u32 split = put(c, OP_SPLIT, 0, 0);
        c->code[split].x = split + 1;
        emit(c, child);
        u32 jump = put(c, OP_JUMP, jumps, 0);
        jumps = jump + 1;
        c->code[split].y = (u32)c->ncode;
      }
      while (jumps != 0) {
        u32 jump = jumps - 1;
        jumps = c->code[jump].x;
        c->code[jump].x = (u32)c->ncode;
      }
      break;
    }
    case NODE_GROUP:
    put(c, OP_SAVE, 2 * n->value, 0);
    emit(c, n->first);
    put(c, OP_SAVE, 2 * n->value + 1, 0);
    break;
    default: emit_repeat(c, n); break;
  }
}

/* ---- building a program ---- */

/* Fills `c->start` from the program `c` emitted: the bytes the first
 * character of a match can begin with, read from the instructions that
 * the start reaches without reading a character. An assertion on the
 * way is taken to hold, so the set is never too small. False where it
 * ran out of memory. */
static bool find_start (struct compiler *c) {
  struct start *st = &c->start;
  memset(st, 0, sizeof *st);
  st->anchored = c->ncode > 1 && c->code[1].op == OP_ASSERT &&
                 c->code[1].x == ASSERT_BEGIN_TEXT;
  /* A small program, the common case, needs no allocation. */
  bool seen_here[START_HERE];
  u32 todo_here[START_HERE];
  bool *seen = seen_here;
  u32 *todo = todo_here;
  if (c->ncode > START_HERE) {
    seen = cosmic_calloc(c->ncode, sizeof *seen);
    todo = cosmic_malloc(c->ncode * sizeof *todo);
    if (seen == NULL || todo == NULL) {
      cosmic_free(seen);
      cosmic_free(todo);
      c->out_of_memory = true;
      return false;
    }
  } else {
    memset(seen_here, 0, c->ncode * sizeof *seen);
  }
  bool high = false, every = false;
  size_t count = 0;
  todo[count++] = 0;
  seen[0] = true;
  while (count > 0 && !every) {
    u32 i = todo[--count];
    const struct inst *in = &c->code[i];
    u32 to[2];
    u32 nto = 0;
    switch (in->op) {
      case OP_JUMP: to[nto++] = in->x; break;
      case OP_SPLIT: to[nto++] = in->x; to[nto++] = in->y; break;
      case OP_SAVE:
      case OP_ASSERT: to[nto++] = i + 1; break;
      case OP_TURN: to[nto++] = i + 1; to[nto++] = in->x; break;
      case OP_MATCH:
      case OP_ANY:
      case OP_ANY_NEWLINE: every = true; break;
      case OP_CHAR:
      if (in->x < 128) {
        st->stop[in->x] = true;
      } else {
        high = true;
      }
      break;
      default: {
        const struct cls *k = &c->cls[in->x];
        for (u32 b = 0; b < 128; b++) {
          if ((k->ascii[b >> 5] >> (b & 31)) & 1u) st->stop[b] = true;
        }
        if (k->count > 0) high = true;
        break;
      }
    }
    for (u32 t = 0; t < nto; t++) {
      if (!seen[to[t]]) {
        seen[to[t]] = true;
        todo[count++] = to[t];
      }
    }
  }
  if (seen != seen_here) {
    cosmic_free(seen);
    cosmic_free(todo);
  }
  if (every) {
    memset(st->stop, 0, sizeof st->stop);
    st->scan = SCAN_NONE;
    return true;
  }
  if (high) memset(st->stop + 128, 1, 128);
  u32 marked = 0;
  for (u32 b = 0; b < 256; b++) {
    if (st->stop[b]) {
      marked++;
      st->byte = b;
    }
  }
  /* No byte starts a match (an empty class): the search ends at once. */
  st->scan = marked == 0 ? SCAN_EMPTY : marked == 1 ? SCAN_BYTE : SCAN_TABLE;
  /* The runs of marked bytes, where they are few enough to test. */
  u32 runs = 0;
  for (u32 b = 0; b < 256 && runs <= RANGES_MAX; b++) {
    if (!st->stop[b] || (b > 0 && st->stop[b - 1])) continue;
    u32 end = b;
    while (end + 1 < 256 && st->stop[end + 1]) end++;
    if (runs < RANGES_MAX) {
      st->low[runs] = (unsigned char)b;
      st->span[runs] = (unsigned char)(end - b);
    }
    runs++;
  }
  st->nranges = runs <= RANGES_MAX ? runs : 0;
  /* The characters from instruction 1 on, up to the first that is not an
   * ASCII CHAR, are where every match starts: the start enters them in
   * order, whatever jumps back into them later. */
  struct literal *prefix = &st->prefix.literal;
  u32 length = 0;
  while (length < PREFIX_MAX && 1 + length < c->ncode &&
         c->code[1 + length].op == OP_CHAR && c->code[1 + length].x < 128) {
    prefix->bytes[length] = (unsigned char)c->code[1 + length].x;
    prefix->fold[length] = 0;
    length++;
  }
  if (length >= 2) {
    st->scan = SCAN_PREFIX;
    prefix->length = length;
  }
  return true;
}

/* Appends `more` to `run`; false, with `run` unchanged, where the two do
 * not fit in one literal. */
static bool literal_join (struct literal *run, const struct literal *more) {
  if (run->length + more->length > NEED_MAX) return false;
  memcpy(run->bytes + run->length, more->bytes, more->length);
  memcpy(run->fold + run->length, more->fold, more->length);
  run->length += more->length;
  return true;
}

static void keep_longer (struct literal *best, const struct literal *run) {
  if (run->length > best->length) *best = *run;
}

/* Reads node `index`: true where it matches only the bytes it leaves in
 * `exact` (a character, or characters and assertions one after another),
 * and in `best` the longest literal every one of its matches holds. A
 * character matches its UTF-8 bytes and no others, but for U+FFFD, which
 * also matches a byte that begins no character, so it is no literal. Under
 * `i` a letter is a class: one of an ASCII letter's two cases alone is a
 * folded byte, but k and s fold with U+212A and U+017F too, so are none. */
static bool literal_of (const struct compiler *c, u32 index, struct literal *exact,
                        struct literal *best) {
  const struct node *n = &c->nodes[index];
  exact->length = 0;
  best->length = 0;
  switch (n->type) {
    case NODE_EMPTY:
    case NODE_ASSERT:
    return true;
    case NODE_CHAR: {
      u32 cp = n->value;
      if (cp == REPLACEMENT_CHAR) return false;
      unsigned char *b = exact->bytes;
      if (cp < 0x80) {
        b[0] = (unsigned char)cp;
        exact->length = 1;
      } else if (cp < 0x800) {
        b[0] = (unsigned char)(0xC0 | (cp >> 6));
        b[1] = (unsigned char)(0x80 | (cp & 0x3F));
        exact->length = 2;
      } else if (cp < 0x10000) {
        b[0] = (unsigned char)(0xE0 | (cp >> 12));
        b[1] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        b[2] = (unsigned char)(0x80 | (cp & 0x3F));
        exact->length = 3;
      } else {
        b[0] = (unsigned char)(0xF0 | (cp >> 18));
        b[1] = (unsigned char)(0x80 | ((cp >> 12) & 0x3F));
        b[2] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        b[3] = (unsigned char)(0x80 | (cp & 0x3F));
        exact->length = 4;
      }
      memset(exact->fold, 0, exact->length);
      *best = *exact;
      return true;
    }
    case NODE_CLASS: {
      const struct cls *k = &c->cls[n->value];
      if (k->count != 0) return false;
      u32 bits = 0;
      for (u32 w = 0; w < 4; w++) bits += (u32)__builtin_popcount(k->ascii[w]);
      if (bits != 2) return false;
      /* The two letters are A-Z in ascii[2] and a-z in ascii[3], each at
       * bit (letter & 31). */
      u32 upper = k->ascii[2] & 0x07FFFFFEu;
      if (upper == 0 || (upper & (upper - 1)) != 0 || (k->ascii[3] & upper) != upper) {
        return false;
      }
      exact->bytes[0] = (unsigned char)(0x60 + __builtin_ctz(upper));
      exact->fold[0] = 0x20;
      exact->length = 1;
      *best = *exact;
      return true;
    }
    case NODE_GROUP:
    return literal_of(c, n->first, exact, best);
    case NODE_CAT: {
      /* `exact` gathers the run of exact children so far. */
      bool whole = true;
      struct literal child_exact, child_best;
      for (u32 child = n->first; child != 0; child = c->nodes[child].next) {
        if (literal_of(c, child, &child_exact, &child_best)) {
          if (literal_join(exact, &child_exact)) continue;
          keep_longer(best, exact);
          *exact = child_exact;
          whole = false;
          continue;
        }
        keep_longer(best, exact);
        keep_longer(best, &child_best);
        exact->length = 0;
        whole = false;
      }
      keep_longer(best, exact);
      if (!whole) exact->length = 0;
      return whole;
    }
    case NODE_REPEAT: {
      struct literal child_exact, child_best;
      (void)literal_of(c, n->first, &child_exact, &child_best);
      if (n->min > 0) *best = child_best;
      return false;
    }
    default:
    return false;
  }
}

/* How common the byte `ch` is in text, higher for more: a guess, from
 * English prose, code and logs, to pick the bytes of a literal a scan
 * finds fewest of. */
static int byte_rank (unsigned char ch) {
  /* strchr finds a NUL in any string: its terminator. */
  if (ch == 0) return 2;
  if (ch == ' ') return 10;
  if (strchr("etaoinsrhl", ch) != NULL) return 9;
  if ((ch >= '0' && ch <= '9') || strchr(".,-_/:=\"'\n", ch) != NULL) return 8;
  if (ch >= 'a' && ch <= 'z') return 7;
  if (ch >= 0x80 && ch <= 0xBF) return 6;
  if (ch >= 'A' && ch <= 'Z') return 5;
  if (ch >= 0x80) return 4;
  if (ch >= 0x20) return 3;
  return 2;
}

/* Picks the two places of the rarest bytes of the literal of `nd`, which
 * its scan looks for, and whether any byte of it is folded. */
static void needle_place (struct needle *nd) {
  const struct literal *l = &nd->literal;
  u32 a = 0;
  for (u32 i = 1; i < l->length; i++) {
    if (byte_rank(l->bytes[i]) < byte_rank(l->bytes[a])) a = i;
  }
  u32 b = a == 0 && l->length > 1 ? 1 : 0;
  for (u32 i = 0; i < l->length; i++) {
    if (i != a && byte_rank(l->bytes[i]) < byte_rank(l->bytes[b])) b = i;
  }
  nd->a = a;
  nd->b = b;
  nd->folded = false;
  for (u32 i = 0; i < l->length; i++) {
    if (l->fold[i] != 0) nd->folded = true;
  }
  nd->first = !nd->folded && byte_rank(l->bytes[0]) <= byte_rank(l->bytes[a]);
}

/* Whether an instruction of the program `c` emitted reads a newline. */
static bool reads_newline (const struct compiler *c) {
  for (size_t i = 0; i < c->ncode; i++) {
    const struct inst *in = &c->code[i];
    if (in->op == OP_ANY_NEWLINE) return true;
    if (in->op == OP_CHAR && in->x == '\n') return true;
    if (in->op == OP_CLASS && ((c->cls[in->x].ascii[0] >> '\n') & 1u) != 0) return true;
  }
  return false;
}

/* Fills `c->start.need` from the tree at `root`: the longest literal every
 * match holds, where the search is not anchored and its start scan does not
 * already look for the same bytes. */
static void find_need (struct compiler *c, u32 root) {
  struct start *st = &c->start;
  struct literal exact;
  struct needle need;
  memset(&need, 0, sizeof need);
  (void)literal_of(c, root, &exact, &need.literal);
  st->need.literal.length = 0;
  st->line_local = false;
  const struct literal *best = &need.literal;
  if (best->length == 0) return;
  /* An anchored search runs the machine at one offset, where a thread
   * dies within the bytes it reads: a scan of the whole text for the
   * literal would cost more than it saves. */
  if (st->anchored || st->scan == SCAN_EMPTY) return;
  needle_place(&need);
  /* Where the start scan looks for these bytes, the literal adds nothing. */
  const struct literal *prefix = &st->prefix.literal;
  if (st->scan == SCAN_PREFIX && !need.folded && best->length <= prefix->length &&
      memcmp(best->bytes, prefix->bytes, best->length) == 0) {
    return;
  }
  if (st->scan == SCAN_BYTE && !need.folded && best->length == 1 &&
      best->bytes[0] == st->byte) {
    return;
  }
  /* One folded letter that is the whole start set: the table scan finds it. */
  if (st->scan == SCAN_TABLE && need.folded && best->length == 1) {
    u32 marked = 0;
    for (u32 b = 0; b < 256; b++) marked += st->stop[b] ? 1u : 0u;
    if (marked == 2 && st->stop[best->bytes[0]] && st->stop[best->bytes[0] ^ 0x20]) return;
  }
  st->need = need;
  st->line_local = !reads_newline(c);
}

/* Whether the instructions of the edges `a` and `b` both read some
 * character. */
static bool edges_meet (const struct compiler *c, const struct edge *a, const struct edge *b) {
  /* MATCH reads none. */
  if (a->op == OP_MATCH || b->op == OP_MATCH) return false;
  for (u32 w = 0; w < 4; w++) {
    if ((a->ascii[w] & b->ascii[w]) != 0) return true;
  }
  if (a->op != OP_CLASS && b->op == OP_CLASS) {
    const struct edge *swap = a;
    a = b;
    b = swap;
  }
  if (a->op == OP_CHAR && b->op == OP_CHAR) return a->x == b->x;
  if (a->op != OP_CLASS) return a->op != OP_CHAR ? b->op != OP_CHAR || b->x >= 128 : a->x >= 128;
  const struct cls *k = &c->cls[a->x];
  if (k->count == 0) return false;
  const struct range *x = c->ranges + k->first, *x_end = x + k->count;
  if (b->op == OP_CLASS) {
    if (c->cls[b->x].count == 0) return false;
    const struct range *y = c->ranges + c->cls[b->x].first, *y_end = y + c->cls[b->x].count;
    while (x < x_end && y < y_end) {
      if (x->hi < y->lo) {
        x++;
      } else if (y->hi < x->lo) {
        y++;
      } else {
        return true;
      }
    }
    return false;
  }
  if (b->op != OP_CHAR) return true;
  for (; x < x_end; x++) {
    if (b->x >= x->lo && b->x <= x->hi) return true;
  }
  return false;
}

/* Fills `e` with the instruction at `at`, which reads a character or is
 * MATCH, and the ASCII characters it reads. */
static void edge_to (const struct compiler *c, struct edge *e, u32 at) {
  const struct inst *in = &c->code[at];
  memset(e, 0, sizeof *e);
  e->op = in->op;
  e->x = in->x;
  switch (in->op) {
    case OP_MATCH: break;
    case OP_CHAR:
    if (in->x < 128) e->ascii[in->x >> 5] = 1u << (in->x & 31);
    break;
    case OP_CLASS: memcpy(e->ascii, c->cls[in->x].ascii, sizeof e->ascii); break;
    default:
    memset(e->ascii, 0xFF, sizeof e->ascii);
    if (in->op == OP_ANY) e->ascii[0] &= ~(1u << '\n');
    break;
  }
}

/* A way put off while the edges of a state are found: the instruction it
 * goes on from, and how much of the path leads there. */
struct fork {
  u32 at;
  u32 count;
};

/* Adds the state whose edges the instruction `at` leads to: false where two
 * of them read the same character, or there are too many. `seen` has the
 * number of the state that last reached each instruction, `number` this
 * one's. An instruction two ways reach is the first way's, unless the
 * program has an assertion, which that way may fail. */
static bool add_state (struct compiler *c, u32 at, u32 number, const u32 *state_of, u32 *seen,
                       bool asserts) {
  struct inst path[WAY_MAX];
  struct fork forks[ONE_WAY_MAX];
  u32 count = 0, nforks = 0;
  size_t first = c->nedges;
  bool match_asserts = false;
  for (;;) {
    const struct inst *in = &c->code[at];
    if (seen[at] == number) {
      if (asserts) return false;
    } else {
      seen[at] = number;
      if (in->op == OP_JUMP) {
        at = in->x;
        continue;
      }
      if (in->op == OP_SPLIT) {
        forks[nforks].at = in->y;
        forks[nforks++].count = count;
        at = in->x;
        continue;
      }
      if (in->op == OP_SAVE || in->op == OP_ASSERT) {
        if (count == WAY_MAX) return false;
        path[count++] = *in;
        at++;
        continue;
      }
      struct edge e;
      edge_to(c, &e, at);
      if (c->nedges - first == EDGES_MAX) return false;
      for (size_t k = first; k < c->nedges; k++) {
        if (edges_meet(c, &c->edges[k], &e)) return false;
      }
      if (!ENSURE(c, edges, edge_capacity, c->nedges + 1) ||
          !ENSURE(c, path, path_capacity, c->npath + count + 1)) {
        return false;
      }
      e.state = state_of[at];
      e.first = (u32)c->npath;
      e.count = count;
      for (u32 k = 0; k < count; k++) {
        if (path[k].op == OP_ASSERT) e.asserts = true;
        c->path[c->npath++] = path[k];
      }
      if (e.op == OP_MATCH) match_asserts = e.asserts;
      e.loops = count == 0 && e.op != OP_MATCH && e.state == c->nstates;
      c->edges[c->nedges++] = e;
    }
    if (nforks == 0) break;
    at = forks[--nforks].at;
    count = forks[nforks].count;
  }
  if (!ENSURE(c, states, state_capacity, c->nstates + 1)) return false;
  for (size_t k = first; k < c->nedges; k++) {
    if (match_asserts) c->edges[k].loops = false;
  }
  c->states[c->nstates].first = (u32)first;
  c->states[c->nstates++].count = (u32)(c->nedges - first);
  return true;
}

/* Fills the one way of the program `c` emitted, or leaves it no state
 * where it has more than one, or is long, or has a TURN. */
static void find_one_way (struct compiler *c) {
  if (c->ncode > ONE_WAY_MAX || c->levels > 0) return;
  u32 state_of[ONE_WAY_MAX] = {0}, seen[ONE_WAY_MAX] = {0};
  u32 states = 1;
  bool asserts = false;
  for (size_t i = 0; i < c->ncode; i++) {
    state_of[i] = c->code[i].op <= OP_CLASS ? states++ : 0;
    if (c->code[i].op == OP_ASSERT) asserts = true;
  }
  bool one = add_state(c, 0, 1, state_of, seen, asserts);
  for (u32 i = 0; one && i < c->ncode; i++) {
    if (c->code[i].op <= OP_CLASS) one = add_state(c, i + 1, state_of[i] + 1, state_of, seen, asserts);
  }
  if (!one) c->nstates = c->nedges = c->npath = 0;
}

bool cosmic_regex_compile (struct compiler *c, const char *pattern, size_t length,
                             u32 flags) {
  if (length > PATTERN_MAX) return refuse(c, 0, "the pattern is more than 65536 bytes");
  c->source = (const unsigned char *)pattern;
  c->length = length;
  c->flags = flags;
  u32 root = 0;
  if (!cosmic_regex_parse(c, &root)) return false;
  u32 slots = 2 * (c->ngroups + 1);
  uint64_t ninst = (uint64_t)c->nodes[root].size + 3;
  if (ninst > PROGRAM_MAX || ninst * slots > CELLS_MAX) {
    return refuse(c, 0, "the pattern is too large");
  }
  c->code = cosmic_malloc((size_t)ninst * sizeof *c->code);
  if (c->code == NULL) {
    c->out_of_memory = true;
    return false;
  }
  put(c, OP_SAVE, 0, 0);
  emit(c, root);
  put(c, OP_SAVE, 1, 0);
  put(c, OP_MATCH, 0, 0);
  /* The marks and the stack of a match hold every instruction at every
   * level: repeats nested in repeats of what can match empty multiply them. */
  if (((uint64_t)c->levels + 1) * c->ncode > MARKS_MAX) {
    return refuse(c, 0, "the pattern is too large");
  }
  if (!find_start(c)) return false;
  if (c->start.scan == SCAN_PREFIX) needle_place(&c->start.prefix);
  find_need(c, root);
  find_one_way(c);
  return !c->out_of_memory;
}

size_t cosmic_regex_program_bytes (const struct compiler *c) {
  return sizeof(struct program) + c->ncode * sizeof *c->code +
         c->ncls * sizeof *c->cls + c->nranges * sizeof *c->ranges +
         c->nstates * sizeof *c->states + c->nedges * sizeof *c->edges +
         c->npath * sizeof *c->path;
}

/* Copies the program `c` built into the block `p` of program_bytes. */
void cosmic_regex_place_program (struct program *p, const struct compiler *c) {
  p->ninst = (u32)c->ncode;
  p->ncls = (u32)c->ncls;
  p->nrange = (u32)c->nranges;
  p->ngroups = c->ngroups;
  p->levels = c->levels;
  p->start = c->start;
  p->scratch = NULL;
  p->inst = (struct inst *)(p + 1);
  p->cls = (struct cls *)(p->inst + p->ninst);
  p->range = (struct range *)(p->cls + p->ncls);
  p->nstate = (u32)c->nstates;
  p->state = (struct state *)(p->range + p->nrange);
  p->edge = (struct edge *)(p->state + p->nstate);
  p->path = (struct inst *)(p->edge + c->nedges);
  if (p->nstate > 0) {
    memcpy(p->state, c->states, p->nstate * sizeof *p->state);
    memcpy(p->edge, c->edges, c->nedges * sizeof *p->edge);
    if (c->npath > 0) memcpy(p->path, c->path, c->npath * sizeof *p->path);
  }
  memcpy(p->inst, c->code, p->ninst * sizeof *p->inst);
  if (c->ncls > 0) memcpy(p->cls, c->cls, c->ncls * sizeof *p->cls);
  if (c->nranges > 0) memcpy(p->range, c->ranges, c->nranges * sizeof *p->range);
}
