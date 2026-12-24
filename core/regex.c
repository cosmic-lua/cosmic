#include "regex.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "bytes.h"
#include "chars.h"
#include "guard.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"

/* The syntax is Perl's with RE2's omissions: no backreference, no
 * lookaround, no atomic group, no possessive quantifier, nothing whose
 * matching can take longer than the subject's length times the
 * program's. A match is a Pike VM over the subject's UTF-8: it keeps
 * every thread of the program that is alive at one place, in the order of
 * their priority, and so finds the match Perl would (the leftmost, and of
 * its alternatives the first), never backing up, and takes a time of
 * O(subject * program) however the pattern nests its repeats: times the
 * depth of those nested repeats whose body can match empty (OP_TURN). A
 * program that never has two threads to keep runs without the lists
 * (struct edge).
 *
 * The limits below bound the compile (a pattern of a million `a{1000}`
 * would otherwise build a program no one can run) and the memory a match
 * holds, which is proportional to the program and the groups, not to the
 * subject. */
#define PATTERN_MAX 65536
#define PROGRAM_MAX 10000
#define GROUP_MAX 99
#define REPEAT_MAX 1000
#define PAREN_MAX 200
#define DEPTH_MAX 1000
#define NAME_MAX_LENGTH 32
/* The cells (an instruction's slot for each capture offset) one thread
 * list holds, at most: a list is 4 bytes a cell. A step can copy a
 * thread's slots for each instruction, so this also bounds the work one
 * byte of text costs. */
#define CELLS_MAX (1u << 17)
/* The marks a match keeps, at most: one for each instruction at each depth
 * of nested repeats whose body can match empty (OP_TURN). A byte of text can
 * cost a step for each. */
#define MARKS_MAX (1u << 15)
/* The most bytes of a literal start a search looks for. */
#define PREFIX_MAX 16
/* The most bytes of a literal every match holds that a search looks for
 * before it runs the machine. */
#define NEED_MAX 32
/* Programs up to this many instructions find their start set on the stack. */
#define START_HERE 256
/* The most runs of start bytes a search tests a vector at a time. */
#define RANGES_MAX 4
/* The most steps a compile takes to build its sets: one for each range of
 * characters added to a set, and one for each letter looked up to fold its
 * case. A Unicode property adds hundreds or thousands of ranges (`\pL` about
 * 1,900, twice over), and under `i` a wide class such as `\D` holds some
 * 3,000 letters with another case. The time and memory go with them, so a
 * pattern of thousands is refused here rather than taking seconds and a
 * gigabyte to build. A compile within it takes a few hundred milliseconds at
 * most. */
#define SET_STEPS_MAX (1u << 20)
/* The most instructions of a program that is tried for a table of its one
 * way (see struct edge), the most edges a state of one has, and the most
 * SAVEs and ASSERTs on an edge. */
#define ONE_WAY_MAX 256
#define EDGES_MAX 8
#define WAY_MAX 16
/* What a search by the one way may read again: this many bytes, and
 * RETRY_RATE times the bytes it has passed. Where most starts fail after a
 * long read (`\S+$`), a higher rate costs more than the threads it puts off. */
#define RETRY_SLACK 256
#define RETRY_RATE 1
#define INFINITY_COUNT UINT32_MAX
#define NO_CHAR UINT32_MAX
#define REPLACEMENT_CHAR 0xFFFDu
#define UNICODE_MAX 0x10FFFFu
#define PROGRAM_TYPE "cosmic.regex.program"

typedef uint32_t u32;

/* The character of the subject at `s`, which is read as UTF-8
 * (core/chars.h): U+FFFD, a byte wide, for a byte that does not start a
 * well-formed sequence. */
static size_t subject_char (const unsigned char *s, size_t n, u32 *cp) {
  if (s[0] < 0x80) {
    *cp = s[0];
    return 1;
  }
  size_t width = cosmic_utf8_decode(s, n, cp);
  if (width == 0) {
    *cp = REPLACEMENT_CHAR;
    return 1;
  }
  return width;
}

/* ---- the program ---- */

enum {
  OP_CHAR,
  OP_ANY,
  OP_ANY_NEWLINE,
  OP_CLASS,
  OP_SPLIT,
  OP_JUMP,
  OP_SAVE,
  OP_ASSERT,
  OP_TURN,
  OP_MATCH,
};

enum {
  ASSERT_BEGIN_TEXT,
  ASSERT_END_TEXT,
  ASSERT_BEGIN_LINE,
  ASSERT_END_LINE,
  ASSERT_WORD,
  ASSERT_NOT_WORD,
  ASSERT_WORD_UNICODE,
  ASSERT_NOT_WORD_UNICODE,
};

enum {
  FLAG_I = 1,
  FLAG_M = 2,
  FLAG_S = 4,
  FLAG_X = 8,
  FLAG_U = 16,
};

/* A SPLIT tries `x` before `y`; a JUMP goes to `x`; a SAVE writes the
 * offset into slot `x`; a CHAR holds its character in `x`, a CLASS its
 * class's index. An ASSERT holds its kind in `x`, and the index of the
 * class of word characters in `y` where the kind is of Unicode's.
 *
 * A TURN ends one turn of a repeat whose body can match empty. In Perl a
 * turn that matched empty ends its repeat: the match goes on past it, and
 * takes no further turn. So `y` is the repeat's level, how many such
 * repeats' turns the body is within, its own included; a turn that matched
 * empty goes to `x`, past the repeat, and one that matched text to the
 * next instruction. `y` of an instruction that reads a character is its
 * level too. */
struct inst {
  u32 op;
  u32 x;
  u32 y;
};

struct range {
  u32 lo;
  u32 hi;
};

/* A set of characters: a bitmap of the ASCII ones, and the ranges at or
 * above 128 in order, as `count` entries of the program's range table from
 * `first`. */
struct cls {
  u32 ascii[4];
  u32 first;
  u32 count;
};

/* Bytes that every match of a node holds, in order and together. Where
 * `fold[i]` is 0x20, `bytes[i]` is a lower-case ASCII letter that stands
 * for both its cases, as under `i`: a byte of text is it where the byte
 * with 0x20 set is. Elsewhere `fold[i]` is 0. */
struct literal {
  u32 length;
  unsigned char bytes[NEED_MAX];
  unsigned char fold[NEED_MAX];
};

/* A literal a search looks for, and two places in it, `a` and `b`, of
 * its rarest bytes, which needle_at looks for together 32 offsets a step;
 * the same place where it is one byte long. `folded` where any byte of it
 * is. `first` where its first byte is as rare as any: a scan for that
 * byte alone reads a vector of text a step, where the scan for two reads
 * two. */
struct needle {
  struct literal literal;
  u32 a;
  u32 b;
  bool folded;
  bool first;
};

/* Where a match can start, which a search reads to pass over the bytes
 * that cannot begin one without running the machine on them. */
struct start {
  /* SCAN_NONE: every offset may start a match (one may be empty, or the
   * first characters are too many to list); SCAN_BYTE: only an offset at
   * `byte`; SCAN_PREFIX: only an offset where the text goes on with
   * `prefix` (2 to PREFIX_MAX bytes, none folded), which every match begins with;
   * SCAN_EMPTY: no offset; SCAN_TABLE: only an offset at a byte `stop` marks, and where the
   * marked bytes are `nranges` runs, the run r from `low[r]` for
   * `span[r]` + 1 bytes, a scan tests 32 bytes a step against them. */
  u32 scan;
  u32 byte;
  struct needle prefix;
  u32 nranges;
  unsigned char low[RANGES_MAX];
  unsigned char span[RANGES_MAX];
  /* The pattern starts with \A: only offset 0 starts a match. */
  bool anchored;
  /* `need` is in every match, anywhere in it: a text from the search's
   * offset that lacks it has no match, and a search says so with one
   * scan. Its length is 0 where no literal is in every match, or where
   * the start scan already looks for it. */
  struct needle need;
  /* No instruction reads a newline, so a match lies within one line, and
   * holds `need`: a search passes over every line before the next line
   * that holds `need`, without running the machine on them. Set only
   * where `need` is. */
  bool line_local;
  /* A byte at or above 0x80 is marked whenever any character at or above
   * U+0080, or U+FFFD, can start a match. */
  bool stop[256];
};

enum { SCAN_NONE, SCAN_BYTE, SCAN_PREFIX, SCAN_TABLE, SCAN_EMPTY };

/* Many programs have one way at most to read any text: after each
 * character they read, no two of the instructions the program leads to read
 * the same next one (`\d+-\d+`, not `\w+\d`). One thread then runs them,
 * with no list of threads kept: a state for each instruction that reads a
 * character, and an edge from it for each such instruction, or MATCH, it
 * leads to, in the order of their priority. State 0 is the program's start.
 *
 * An edge is that instruction (`op` and `x`), the ASCII characters it reads
 * in `ascii`, and the SAVEs and ASSERTs on the way to it, `count` of the
 * path table from `first`. */
struct edge {
  u32 op;
  u32 x;
  u32 ascii[4];
  u32 state;
  u32 first;
  u32 count;
  /* An ASSERT is on the way. */
  bool asserts;
  /* It leads from a state to the same with nothing on the way, and where
   * the state may match it may at every offset: a run of the characters it
   * reads is passed over at once. */
  bool loops;
};

/* The edges of a state: `count` of the edge table from `first`. */
struct state {
  u32 first;
  u32 count;
};

/* The userdata of a compiled pattern. The arrays are in the same block,
 * after the header. User value 1 is the match's scratch memory, made at the
 * first match. */
struct program {
  u32 ninst;
  u32 ncls;
  u32 nrange;
  u32 ngroups;
  /* The deepest level of a TURN: 0 where there is none. */
  u32 levels;
  struct start start;
  struct inst *inst;
  struct cls *cls;
  struct range *range;
  /* The one way of the program: no state where it has more than one. */
  u32 nstate;
  struct state *state;
  struct edge *edge;
  struct inst *path;
  /* The scratch memory of a match, made at the first: user value 1 keeps
   * it alive as long as the program. */
  struct scratch *scratch;
};

/* ---- the compiler: pattern to tree to program ---- */

enum {
  NODE_EMPTY,
  NODE_CHAR,
  NODE_ANY,
  NODE_ANY_NEWLINE,
  NODE_CLASS,
  NODE_ASSERT,
  NODE_CAT,
  NODE_ALT,
  NODE_GROUP,
  NODE_REPEAT,
};

/* A node of the pattern's tree. Children are a list through `next`; node
 * 0 is none. `size` is the instructions the node compiles to, and `depth`
 * its height, so a pattern is refused before the program is built. */
struct node {
  u32 type;
  u32 value;
  u32 first;
  u32 next;
  u32 min;
  u32 max;
  u32 size;
  u32 depth;
  bool greedy;
  /* It can match without reading a character. */
  bool nullable;
};

struct name {
  size_t at;
  size_t length;
  u32 index;
};

struct rset {
  struct range *range;
  size_t count;
  size_t capacity;
};

struct compiler {
  const unsigned char *source;
  size_t length;
  size_t pos;
  u32 flags;
  u32 ngroups;
  struct node *nodes;
  size_t nnodes, node_capacity;
  struct cls *cls;
  size_t ncls, cls_capacity;
  struct range *ranges;
  size_t nranges, range_capacity;
  struct name *names;
  size_t nnames, name_capacity;
  struct rset work;
  struct rset spare;
  struct inst *code;
  size_t ncode;
  /* The level (see TURN) of the instructions being emitted, and the
   * deepest so far. */
  u32 level, levels;
  /* The index plus one of the class of Unicode's word characters, which
   * every `\b` under `u` shares; 0 until the first. */
  u32 word_class;
  /* The one way of the program, for struct program. */
  struct state *states;
  size_t nstates, state_capacity;
  struct edge *edges;
  size_t nedges, edge_capacity;
  struct inst *path;
  size_t npath, path_capacity;
  /* The steps taken to build sets so far, which SET_STEPS_MAX bounds. */
  size_t set_steps;
  struct start start;
  const char *error;
  size_t error_at;
  bool out_of_memory;
};

static bool grow (void **block, size_t *capacity, size_t need, size_t size) {
  if (need <= *capacity) return true;
  size_t next = *capacity == 0 ? 16 : *capacity;
  while (next < need) {
    if (next > SIZE_MAX / 2 / size) return false;
    next *= 2;
  }
  void *fresh = cosmic_realloc(*block, next * size);
  if (fresh == NULL) return false;
  *block = fresh;
  *capacity = next;
  return true;
}

/* Makes room for `need` entries of the array `field` (whose capacity is
 * `field_capacity`) in the compiler, or marks it out of memory. */
#define ENSURE(c, field, field_capacity, need)                               \
  (grow_into((void **)&(c)->field, &(c)->field_capacity, (need),             \
             sizeof *(c)->field, (c)))

static bool grow_into (void **field, size_t *capacity, size_t need, size_t size,
                       struct compiler *c) {
  void *block = *field;
  bool ok = grow(&block, capacity, need, size);
  *field = block;
  if (!ok) c->out_of_memory = true;
  return ok;
}

static bool refuse (struct compiler *c, size_t at, const char *message) {
  if (c->error == NULL && !c->out_of_memory) {
    c->error = message;
    c->error_at = at;
  }
  return false;
}

static void release_compiler (void *resource) {
  struct compiler *c = resource;
  cosmic_free(c->nodes);
  cosmic_free(c->cls);
  cosmic_free(c->ranges);
  cosmic_free(c->names);
  cosmic_free(c->work.range);
  cosmic_free(c->spare.range);
  cosmic_free(c->code);
  cosmic_free(c->states);
  cosmic_free(c->edges);
  cosmic_free(c->path);
  cosmic_free(c);
}

/* ---- sets of characters ---- */

/* Counts one step of building a set, and refuses the pattern past the most. */
static bool set_step (struct compiler *c) {
  if (++c->set_steps <= SET_STEPS_MAX) return true;
  return refuse(c, c->pos, "the pattern's classes are too large: use fewer Unicode properties, or fewer classes under i");
}

static bool rset_add (struct compiler *c, struct rset *set, u32 lo, u32 hi) {
  if (!set_step(c)) return false;
  if (!grow_into((void **)&set->range, &set->capacity, set->count + 1,
                 sizeof *set->range, c)) {
    return false;
  }
  set->range[set->count].lo = lo;
  set->range[set->count].hi = hi;
  set->count++;
  return true;
}

static int compare_ranges (const void *a, const void *b) {
  const struct range *x = a, *y = b;
  if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
  if (x->hi != y->hi) return x->hi < y->hi ? -1 : 1;
  return 0;
}

/* Sorts the ranges and joins those that overlap or touch. */
static void rset_normalize (struct rset *set) {
  if (set->count < 2) return;
  qsort(set->range, set->count, sizeof *set->range, compare_ranges);
  size_t out = 0;
  for (size_t i = 1; i < set->count; i++) {
    if (set->range[i].lo <= set->range[out].hi + 1) {
      if (set->range[i].hi > set->range[out].hi) {
        set->range[out].hi = set->range[i].hi;
      }
    } else {
      set->range[++out] = set->range[i];
    }
  }
  set->count = out + 1;
}

/* Replaces the set by the characters it lacks, U+0000 to U+10FFFF. */
static bool rset_negate (struct compiler *c, struct rset *set) {
  rset_normalize(set);
  struct rset *out = &c->spare;
  out->count = 0;
  u32 next = 0;
  bool past = false;
  for (size_t i = 0; i < set->count; i++) {
    if (set->range[i].lo > next) {
      if (!rset_add(c, out, next, set->range[i].lo - 1)) return false;
    }
    if (set->range[i].hi >= UNICODE_MAX) {
      past = true;
      break;
    }
    next = set->range[i].hi + 1;
  }
  if (!past && !rset_add(c, out, next, UNICODE_MAX)) return false;
  struct rset swap = *set;
  *set = *out;
  *out = swap;
  return true;
}

#include "regex_unicode.c"

#define ORBIT_COUNT (sizeof unicode_orbits / sizeof *unicode_orbits)

/* The index of the first entry of unicode_orbits at or after `cp`. */
static size_t orbit_at (u32 cp) {
  size_t lo = 0, hi = ORBIT_COUNT;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (unicode_orbits[mid][0] < cp) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/* The next character of the case orbit of `cp`: `cp` itself where it has
 * no other case. */
static u32 orbit_next (u32 cp) {
  size_t at = orbit_at(cp);
  return at < ORBIT_COUNT && unicode_orbits[at][0] == cp ? unicode_orbits[at][1] : cp;
}

/* Whether `cp` is in the first `count` ranges of the set, which are in
 * order. */
static bool rset_has (const struct rset *set, size_t count, u32 cp) {
  size_t lo = 0, hi = count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (set->range[mid].hi < cp) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo < count && set->range[lo].lo <= cp;
}

/* Adds to the set every character that a simple case folding joins to
 * one in it: each of Unicode's case orbits that meets it, whole. Most sets
 * of letters hold nearly all of them already, so each is looked for first. */
static bool rset_fold (struct compiler *c, struct rset *set) {
  rset_normalize(set);
  size_t count = set->count;
  for (size_t i = 0; i < count; i++) {
    u32 lo = set->range[i].lo, hi = set->range[i].hi;
    for (size_t k = orbit_at(lo); k < ORBIT_COUNT && unicode_orbits[k][0] <= hi; k++) {
      u32 cp = unicode_orbits[k][0];
      if (!set_step(c)) return false;
      for (u32 other = unicode_orbits[k][1]; other != cp; other = orbit_next(other)) {
        if (!rset_has(set, count, other) && !rset_add(c, set, other, other)) return false;
      }
    }
  }
  return true;
}

static bool rset_add_all (struct compiler *c, struct rset *set,
                          const struct range *ranges, size_t n) {
  for (size_t i = 0; i < n; i++) {
    if (!rset_add(c, set, ranges[i].lo, ranges[i].hi)) return false;
  }
  return true;
}

static const struct range range_digit[] = {{'0', '9'}};
static const struct range range_word[] = {
  {'0', '9'}, {'A', 'Z'}, {'_', '_'}, {'a', 'z'}};
static const struct range range_space[] = {{9, 13}, {' ', ' '}};
static const struct range range_alnum[] = {{'0', '9'}, {'A', 'Z'}, {'a', 'z'}};
static const struct range range_alpha[] = {{'A', 'Z'}, {'a', 'z'}};
static const struct range range_ascii[] = {{0, 127}};
static const struct range range_blank[] = {{9, 9}, {' ', ' '}};
static const struct range range_cntrl[] = {{0, 31}, {127, 127}};
static const struct range range_graph[] = {{33, 126}};
static const struct range range_lower[] = {{'a', 'z'}};
static const struct range range_print[] = {{32, 126}};
static const struct range range_punct[] = {
  {33, 47}, {58, 64}, {91, 96}, {123, 126}};
static const struct range range_upper[] = {{'A', 'Z'}};
static const struct range range_xdigit[] = {
  {'0', '9'}, {'A', 'F'}, {'a', 'f'}};

#define POSIX_ENTRY(label, array) \
  {label, array, sizeof array / sizeof *array}

static const struct {
  const char *name;
  const struct range *ranges;
  size_t count;
} posix_classes[] = {
  POSIX_ENTRY("alnum", range_alnum),   POSIX_ENTRY("alpha", range_alpha),
  POSIX_ENTRY("ascii", range_ascii),   POSIX_ENTRY("blank", range_blank),
  POSIX_ENTRY("cntrl", range_cntrl),   POSIX_ENTRY("digit", range_digit),
  POSIX_ENTRY("graph", range_graph),   POSIX_ENTRY("lower", range_lower),
  POSIX_ENTRY("print", range_print),   POSIX_ENTRY("punct", range_punct),
  POSIX_ENTRY("space", range_space),   POSIX_ENTRY("upper", range_upper),
  POSIX_ENTRY("word", range_word),     POSIX_ENTRY("xdigit", range_xdigit),
};

/* Unicode's letters, marks, decimal digits, connectors and the rest of its
 * Alphabetic characters, as \w is under `u` (UTS #18, annex C): the general
 * categories, and the letters in circles and squares and the two joiners,
 * which no category here tells apart. */
static const char *const categories_word[] = {"L", "M", "Nd", "Nl", "Pc", NULL};
static const struct range range_word_more[] = {
  {0x200C, 0x200D}, {0x24B6, 0x24E9}, {0x1F130, 0x1F149}, {0x1F150, 0x1F169},
  {0x1F170, 0x1F189}};
static const char *const categories_digit[] = {"Nd", NULL};
/* Unicode's White_Space: the separators, the ASCII ones and NEXT LINE. */
static const char *const categories_space[] = {"Z", NULL};
static const struct range range_space_more[] = {{9, 13}, {0x85, 0x85}};

static bool add_property (struct compiler *c, struct rset *set, const unsigned char *name,
                          size_t length, bool *found);

/* Adds the characters `\d`, `\w` or `\s` (the lower-case `letter`) matches
 * under `u`. */
static bool add_unicode_shorthand (struct compiler *c, struct rset *set,
                                   unsigned char letter) {
  const char *const *category = letter == 'd' ? categories_digit
                              : letter == 'w' ? categories_word : categories_space;
  for (; *category != NULL; category++) {
    bool found;
    if (!add_property(c, set, (const unsigned char *)*category, strlen(*category), &found)) {
      return false;
    }
  }
  if (letter == 'w') {
    return rset_add_all(c, set, range_word_more, sizeof range_word_more / sizeof *range_word_more);
  }
  if (letter == 's') {
    return rset_add_all(c, set, range_space_more, sizeof range_space_more / sizeof *range_space_more);
  }
  return true;
}

/* Adds the set a letter after a backslash names (`d`, `w`, `s` and, in
 * capitals, what they lack) to `set`; false in `*named` when it names none. */
static bool add_shorthand (struct compiler *c, struct rset *set, unsigned char letter,
                           bool *named) {
  const struct range *ranges;
  size_t count;
  *named = true;
  switch (letter) {
    case 'd': case 'D': ranges = range_digit; count = 1; break;
    case 'w': case 'W': ranges = range_word; count = 4; break;
    case 's': case 'S': ranges = range_space; count = 2; break;
    default: *named = false; return true;
  }
  bool unicode = (c->flags & FLAG_U) != 0;
  unsigned char lower = letter | 0x20;
  if (letter >= 'a') {
    return unicode ? add_unicode_shorthand(c, set, lower) : rset_add_all(c, set, ranges, count);
  }
  /* The complement is built apart and joined to the set, folded before
   * it is taken where the case is ignored: the complement of a set that
   * holds each case of its letters holds each case too, while `\W`
   * folded after would take in `k` with U+212A KELVIN SIGN. */
  struct rset piece = {NULL, 0, 0};
  bool ok = unicode ? add_unicode_shorthand(c, &piece, lower)
                    : rset_add_all(c, &piece, ranges, count);
  if (ok && (c->flags & FLAG_I) != 0) ok = rset_fold(c, &piece);
  if (ok) ok = rset_negate(c, &piece);
  if (ok) ok = rset_add_all(c, set, piece.range, piece.count);
  cosmic_free(piece.range);
  return ok;
}

/* ---- the tree ---- */

static u32 new_node (struct compiler *c, u32 type) {
  if (!ENSURE(c, nodes, node_capacity, c->nnodes + 1)) return 0;
  u32 index = (u32)c->nnodes++;
  struct node *n = &c->nodes[index];
  memset(n, 0, sizeof *n);
  n->type = type;
  n->greedy = true;
  return index;
}

/* Sets a new node's size and depth from its children and refuses what
 * would be too large to run. */
static bool measure (struct compiler *c, u32 index, uint64_t size, size_t at) {
  struct node *n = &c->nodes[index];
  uint32_t depth = 0;
  for (u32 child = n->first; child != 0; child = c->nodes[child].next) {
    if (c->nodes[child].depth > depth) depth = c->nodes[child].depth;
  }
  if (size > PROGRAM_MAX) return refuse(c, at, "the pattern is too large");
  if (depth + 1 > DEPTH_MAX) return refuse(c, at, "the pattern is nested too deeply");
  n->size = (u32)size;
  n->depth = depth + 1;
  return true;
}

static bool leaf (struct compiler *c, u32 type, u32 value, size_t at, u32 *out) {
  u32 index = new_node(c, type);
  if (index == 0) return false;
  c->nodes[index].value = value;
  c->nodes[index].nullable = type == NODE_EMPTY || type == NODE_ASSERT;
  *out = index;
  return measure(c, index, type == NODE_EMPTY ? 0 : 1, at);
}

/* Normalizes the work set and adds it to the program's table of classes,
 * at `*index`. */
static bool add_class (struct compiler *c, u32 *index) {
  rset_normalize(&c->work);
  struct cls k;
  memset(&k, 0, sizeof k);
  k.first = (u32)c->nranges;
  for (size_t i = 0; i < c->work.count; i++) {
    u32 lo = c->work.range[i].lo, hi = c->work.range[i].hi;
    for (u32 ch = lo; ch <= hi && ch < 128; ch++) k.ascii[ch >> 5] |= 1u << (ch & 31);
    if (hi >= 128) {
      if (!ENSURE(c, ranges, range_capacity, c->nranges + 1)) return false;
      c->ranges[c->nranges].lo = lo > 128 ? lo : 128;
      c->ranges[c->nranges].hi = hi;
      c->nranges++;
      k.count++;
    }
  }
  if (!ENSURE(c, cls, cls_capacity, c->ncls + 1)) return false;
  *index = (u32)c->ncls;
  c->cls[c->ncls++] = k;
  return true;
}

/* A class node of the work set, which must be whole: folded where the
 * pattern says, and negated. */
static bool class_of_work (struct compiler *c, size_t at, u32 *out) {
  u32 index;
  return add_class(c, &index) && leaf(c, NODE_CLASS, index, at, out);
}

static bool char_node (struct compiler *c, u32 cp, size_t at, u32 *out) {
  if ((c->flags & FLAG_I) != 0 && orbit_next(cp) != cp) {
    c->work.count = 0;
    if (!rset_add(c, &c->work, cp, cp)) return false;
    if (!rset_fold(c, &c->work)) return false;
    return class_of_work(c, at, out);
  }
  return leaf(c, NODE_CHAR, cp, at, out);
}

/* ---- the parser ---- */

static bool parse_alt (struct compiler *c, u32 parens, u32 *out);

static bool at_end (const struct compiler *c) {
  return c->pos >= c->length;
}

static unsigned char peek (const struct compiler *c) {
  return c->source[c->pos];
}

static bool is_space_char (unsigned char ch) {
  return ch == ' ' || (ch >= 9 && ch <= 13);
}

/* In an `x` pattern, steps over white space and `#` comments. */
static void skip_blanks (struct compiler *c) {
  if ((c->flags & FLAG_X) == 0) return;
  while (!at_end(c)) {
    if (is_space_char(peek(c))) {
      c->pos++;
    } else if (peek(c) == '#') {
      while (!at_end(c) && peek(c) != '\n') c->pos++;
    } else {
      break;
    }
  }
}


/* Reads the character of the pattern at the position. */
static bool read_char (struct compiler *c, u32 *cp) {
  size_t width = cosmic_utf8_decode(c->source + c->pos, c->length - c->pos, cp);
  if (width == 0) return refuse(c, c->pos, "the pattern is not valid UTF-8");
  c->pos += width;
  return true;
}

enum { ESCAPE_CHAR, ESCAPE_SET, ESCAPE_ASSERT };

/* Adds the characters of the property whose name is the `length` bytes
 * at `name` to `set`: a general category of two letters, one of one letter
 * (every category that begins with it), a script, or `Any`. False where
 * there is no such property. */
static bool add_property (struct compiler *c, struct rset *set, const unsigned char *name,
                          size_t length, bool *found) {
  *found = false;
  if (length == 3 && memcmp(name, "Any", 3) == 0) {
    *found = true;
    return rset_add(c, set, 0, UNICODE_MAX);
  }
  size_t count = sizeof unicode_properties / sizeof *unicode_properties;
  for (size_t k = 0; k < count; k++) {
    const struct unicode_property *prop = &unicode_properties[k];
    size_t n = strlen(prop->name);
    /* A one-letter name is every two-letter category it begins. */
    bool category = length == 1 && strchr("CLMNPSZ", name[0]) != NULL;
    bool hit = n == length ? memcmp(prop->name, name, length) == 0
                           : category && n == 2 && prop->name[0] == (char)name[0];
    if (!hit) continue;
    *found = true;
    for (u32 r = prop->first; r < prop->first + prop->count; r++) {
      if (!rset_add(c, set, unicode_bounds[2 * r], unicode_bounds[2 * r + 1])) return false;
    }
  }
  return true;
}

/* Reads a property after `\p` or `\P`, whose letter is at the position:
 * `\pL`, `\p{Greek}` or `\p{^Greek}`; `\P` and `^` take the characters
 * it lacks. Adds them to `set`. */
static bool parse_property (struct compiler *c, struct rset *set, size_t at) {
  bool negate = c->source[c->pos] == 'P';
  c->pos++;
  if (at_end(c)) return refuse(c, at, "\\p needs a property: \\pL or \\p{Greek}");
  const unsigned char *name = c->source + c->pos;
  size_t length = 1;
  if (peek(c) == '{') {
    size_t close = c->pos + 1;
    while (close < c->length && c->source[close] != '}') close++;
    if (close >= c->length) return refuse(c, at, "\\p{ has no closing }");
    name = c->source + c->pos + 1;
    length = close - c->pos - 1;
    c->pos = close + 1;
    if (length > 0 && name[0] == '^') {
      negate = !negate;
      name++;
      length--;
    }
  } else if (peek(c) >= 'A' && peek(c) <= 'Z') {
    c->pos++;
  } else {
    return refuse(c, at, "\\p needs a property: \\pL or \\p{Greek}");
  }
  struct rset piece = {NULL, 0, 0};
  bool found = false;
  bool ok = add_property(c, &piece, name, length, &found);
  if (ok && !found) {
    ok = refuse(c, at, "unknown Unicode property: a general category (L, Lu, Nd...), a script (Greek, Han...) or Any");
  }
  /* Folded before the complement, as add_shorthand says. */
  if (ok && negate && (c->flags & FLAG_I) != 0) ok = rset_fold(c, &piece);
  if (ok && negate) ok = rset_negate(c, &piece);
  if (ok) ok = rset_add_all(c, set, piece.range, piece.count);
  cosmic_free(piece.range);
  return ok;
}

/* Reads an escape; the position is just past the backslash. A character
 * comes back in `*value`, a set (`\d`) is added to `set`, and a zero-width
 * assertion (outside a class) is its kind in `*value`. */
static bool parse_escape (struct compiler *c, bool in_class, struct rset *set,
                          int *kind, u32 *value) {
  size_t at = c->pos - 1;
  if (at_end(c)) return refuse(c, at, "the pattern ends in a backslash");
  unsigned char ch = peek(c);
  bool named = false;
  if (!add_shorthand(c, set, ch, &named)) return false;
  if (named) {
    c->pos++;
    *kind = ESCAPE_SET;
    return true;
  }
  *kind = ESCAPE_CHAR;
  if (!in_class) {
    int assertion = -1;
    switch (ch) {
      case 'A': assertion = ASSERT_BEGIN_TEXT; break;
      case 'z': assertion = ASSERT_END_TEXT; break;
      case 'b': assertion = ASSERT_WORD; break;
      case 'B': assertion = ASSERT_NOT_WORD; break;
      default: break;
    }
    if (assertion >= 0) {
      if ((c->flags & FLAG_U) != 0) {
        if (assertion == ASSERT_WORD) assertion = ASSERT_WORD_UNICODE;
        if (assertion == ASSERT_NOT_WORD) assertion = ASSERT_NOT_WORD_UNICODE;
      }
      c->pos++;
      *kind = ESCAPE_ASSERT;
      *value = (u32)assertion;
      return true;
    }
  }
  switch (ch) {
    case 'n': c->pos++; *value = '\n'; return true;
    case 't': c->pos++; *value = '\t'; return true;
    case 'r': c->pos++; *value = '\r'; return true;
    case 'f': c->pos++; *value = '\f'; return true;
    case 'v': c->pos++; *value = '\v'; return true;
    case 'a': c->pos++; *value = 7; return true;
    case '0':
    c->pos++;
    if (!at_end(c) && peek(c) >= '0' && peek(c) <= '9') {
      return refuse(c, at, "octal escapes are not supported; write \\x{...}");
    }
    *value = 0;
    return true;
    case 'x': {
      c->pos++;
      u32 v = 0;
      if (!at_end(c) && peek(c) == '{') {
        c->pos++;
        size_t digits = 0;
        while (!at_end(c) && cosmic_hex_digit(peek(c)) >= 0) {
          v = v * 16 + (u32)cosmic_hex_digit(peek(c));
          if (v > UNICODE_MAX) return refuse(c, at, "the character is past U+10FFFF");
          digits++;
          c->pos++;
        }
        if (digits == 0 || at_end(c) || peek(c) != '}') {
          return refuse(c, at, "\\x{...} needs hexadecimal digits and a closing }");
        }
        c->pos++;
      } else {
        if (c->length - c->pos < 2 || cosmic_hex_digit(c->source[c->pos]) < 0 ||
            cosmic_hex_digit(c->source[c->pos + 1]) < 0) {
          return refuse(c, at, "\\x needs two hexadecimal digits, or {...}");
        }
        v = (u32)(cosmic_hex_digit(c->source[c->pos]) * 16 + cosmic_hex_digit(c->source[c->pos + 1]));
        c->pos += 2;
      }
      if (v >= 0xD800 && v <= 0xDFFF) return refuse(c, at, "a surrogate is not a character");
      *value = v;
      return true;
    }
    case 'p': case 'P':
    if (!parse_property(c, set, at)) return false;
    *kind = ESCAPE_SET;
    return true;
    default: break;
  }
  if (ch >= '1' && ch <= '9') {
    return refuse(c, at, "backreferences are not supported");
  }
  if (ch >= 0x80) return read_char(c, value);
  if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
    return refuse(c, at, "unknown escape sequence");
  }
  c->pos++;
  *value = ch;
  return true;
}

/* Parses `[:name:]` where the position is at its `[`, adding the set
 * to `set`; `*found` is false, with the position unmoved, where it is not
 * one. */
static bool parse_posix (struct compiler *c, struct rset *set, bool *found) {
  *found = false;
  size_t start = c->pos;
  if (c->length - start < 4 || c->source[start + 1] != ':') return true;
  size_t i = start + 2;
  bool negated = false;
  if (c->source[i] == '^') {
    negated = true;
    i++;
  }
  size_t name_at = i;
  while (i < c->length && c->source[i] >= 'a' && c->source[i] <= 'z') i++;
  if (c->length - i < 2 || c->source[i] != ':' || c->source[i + 1] != ']') return true;
  size_t name_length = i - name_at;
  for (size_t k = 0; k < sizeof posix_classes / sizeof *posix_classes; k++) {
    if (strlen(posix_classes[k].name) == name_length &&
        memcmp(posix_classes[k].name, c->source + name_at, name_length) == 0) {
      *found = true;
      c->pos = i + 2;
      if (!negated) return rset_add_all(c, set, posix_classes[k].ranges, posix_classes[k].count);
      struct rset piece = {NULL, 0, 0};
      bool ok = rset_add_all(c, &piece, posix_classes[k].ranges, posix_classes[k].count);
      /* Folded before the complement, as add_shorthand says. */
      if (ok && (c->flags & FLAG_I) != 0) ok = rset_fold(c, &piece);
      if (ok) {
        struct rset saved = c->work;
        c->work = piece;
        ok = rset_negate(c, &c->work);
        piece = c->work;
        c->work = saved;
        if (ok) ok = rset_add_all(c, set, piece.range, piece.count);
      }
      cosmic_free(piece.range);
      return ok;
    }
  }
  return refuse(c, start, "unknown character class name");
}

/* Parses a bracketed class; the position is just past the `[`. */
static bool parse_class (struct compiler *c, size_t at, u32 *out) {
  c->work.count = 0;
  bool negate = false;
  if (!at_end(c) && peek(c) == '^') {
    negate = true;
    c->pos++;
  }
  bool first = true;
  for (;;) {
    if (at_end(c)) return refuse(c, at, "the class has no closing ]");
    if (peek(c) == ']' && !first) {
      c->pos++;
      break;
    }
    first = false;
    size_t item_at = c->pos;
    u32 lo = 0;
    bool is_char = true;
    if (peek(c) == '[') {
      bool found = false;
      if (!parse_posix(c, &c->work, &found)) return false;
      if (found) is_char = false;
    }
    if (is_char) {
      if (peek(c) == '\\') {
        c->pos++;
        int kind = ESCAPE_CHAR;
        if (!parse_escape(c, true, &c->work, &kind, &lo)) return false;
        if (kind == ESCAPE_SET) is_char = false;
      } else if (!read_char(c, &lo)) {
        return false;
      }
    }
    if (!is_char) continue;
    u32 hi = lo;
    if (c->length - c->pos >= 2 && peek(c) == '-' && c->source[c->pos + 1] != ']') {
      c->pos++;
      int kind = ESCAPE_CHAR;
      if (peek(c) == '\\') {
        c->pos++;
        if (!parse_escape(c, true, &c->work, &kind, &hi)) return false;
        if (kind == ESCAPE_SET) return refuse(c, item_at, "a class cannot be the end of a range");
      } else if (peek(c) == '[' && c->length - c->pos >= 2 && c->source[c->pos + 1] == ':') {
        return refuse(c, item_at, "a class cannot be the end of a range");
      } else if (!read_char(c, &hi)) {
        return false;
      }
      if (hi < lo) return refuse(c, item_at, "the range runs backwards");
    }
    if (!rset_add(c, &c->work, lo, hi)) return false;
  }
  if ((c->flags & FLAG_I) != 0 && !rset_fold(c, &c->work)) return false;
  if (negate && !rset_negate(c, &c->work)) return false;
  return class_of_work(c, at, out);
}

/* Reads `{n}`, `{n,}` or `{n,m}` at the position. `*valid` is false, the
 * position unmoved, where the text is not one: the `{` is then a
 * character of its own. */
static bool parse_braces (struct compiler *c, u32 *min, u32 *max, bool *valid) {
  *valid = false;
  size_t i = c->pos + 1;
  size_t at = c->pos;
  u32 low = 0, high = 0;
  size_t digits = 0;
  while (i < c->length && c->source[i] >= '0' && c->source[i] <= '9') {
    low = low > 100000 ? low : low * 10 + (u32)(c->source[i] - '0');
    digits++;
    i++;
  }
  if (digits == 0 || i >= c->length) return true;
  high = low;
  if (c->source[i] == ',') {
    i++;
    size_t more = 0;
    high = 0;
    while (i < c->length && c->source[i] >= '0' && c->source[i] <= '9') {
      high = high > 100000 ? high : high * 10 + (u32)(c->source[i] - '0');
      more++;
      i++;
    }
    if (more == 0) high = INFINITY_COUNT;
    if (i >= c->length) return true;
  }
  if (c->source[i] != '}') return true;
  if (low > REPEAT_MAX || (high != INFINITY_COUNT && high > REPEAT_MAX)) {
    return refuse(c, at, "the repeat count is more than 1000");
  }
  if (high != INFINITY_COUNT && high < low) return refuse(c, at, "the repeat counts run backwards");
  c->pos = i + 1;
  *min = low;
  *max = high;
  *valid = true;
  return true;
}

/* Reads a repeat operator at the position, if one is there. */
static bool parse_quantifier (struct compiler *c, u32 *min, u32 *max, bool *greedy,
                              bool *found) {
  *found = false;
  if (at_end(c)) return true;
  switch (peek(c)) {
    case '*': *min = 0; *max = INFINITY_COUNT; c->pos++; break;
    case '+': *min = 1; *max = INFINITY_COUNT; c->pos++; break;
    case '?': *min = 0; *max = 1; c->pos++; break;
    case '{': {
      bool valid = false;
      if (!parse_braces(c, min, max, &valid)) return false;
      if (!valid) return true;
      break;
    }
    default: return true;
  }
  *found = true;
  *greedy = true;
  if (!at_end(c) && peek(c) == '?') {
    *greedy = false;
    c->pos++;
  }
  return true;
}

/* How many instructions the repeat `{min,max}` of a body of `size` takes,
 * whose body can match empty where `nullable` (see emit_repeat). */
static uint64_t repeat_size (u32 min, u32 max, uint64_t size, bool nullable) {
  if (max == 0) return 0;
  u32 turn = nullable ? 1 : 0;
  if (max == INFINITY_COUNT) return (min == 0 ? size + 2 : (uint64_t)min * size + 1) + turn;
  uint64_t all = (uint64_t)min * size + (uint64_t)(max - min) * (size + 1);
  if (max == min) return all;
  return all + (uint64_t)turn * (max - min - (min == 0 ? 1 : 0));
}

static bool add_name (struct compiler *c, size_t at, size_t length, u32 index) {
  if (length == 0 || length > NAME_MAX_LENGTH) {
    return refuse(c, at, "a group name is one to 32 letters, digits and underscores");
  }
  for (size_t i = 0; i < length; i++) {
    unsigned char ch = c->source[at + i];
    bool letter = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_';
    bool digit = ch >= '0' && ch <= '9';
    if (!letter && !(digit && i > 0)) {
      return refuse(c, at + i, "a group name is letters, digits and underscores, not starting with a digit");
    }
  }
  for (size_t i = 0; i < c->nnames; i++) {
    if (c->names[i].length == length &&
        memcmp(c->source + c->names[i].at, c->source + at, length) == 0) {
      return refuse(c, at, "two groups have the same name");
    }
  }
  if (!ENSURE(c, names, name_capacity, c->nnames + 1)) return false;
  c->names[c->nnames].at = at;
  c->names[c->nnames].length = length;
  c->names[c->nnames].index = index;
  c->nnames++;
  return true;
}

static u32 flag_of (unsigned char ch) {
  switch (ch) {
    case 'i': return FLAG_I;
    case 'm': return FLAG_M;
    case 's': return FLAG_S;
    case 'x': return FLAG_X;
    case 'u': return FLAG_U;
    default: return 0;
  }
}

/* Parses what follows `(`: a group of any kind, or a flag setting. */
static bool parse_group (struct compiler *c, u32 parens, size_t at, u32 *out) {
  u32 capture = 0;
  u32 saved_flags = c->flags;
  if (!at_end(c) && peek(c) == '?') {
    c->pos++;
    if (at_end(c)) return refuse(c, at, "the group has no closing )");
    unsigned char ch = peek(c);
    bool named = false;
    if (ch == 'P') {
      c->pos++;
      if (at_end(c) || peek(c) != '<') {
        return refuse(c, at, "(?P is a named group, (?P<name>...); backreferences are not supported");
      }
      named = true;
    } else if (ch == '<') {
      if (c->length - c->pos >= 2 && (c->source[c->pos + 1] == '=' || c->source[c->pos + 1] == '!')) {
        return refuse(c, at, "lookaround is not supported");
      }
      named = true;
    }
    if (named) {
      c->pos++;
      size_t name_at = c->pos;
      while (!at_end(c) && peek(c) != '>') c->pos++;
      if (at_end(c)) return refuse(c, at, "the group name has no closing >");
      if (c->ngroups >= GROUP_MAX) return refuse(c, at, "the pattern has more than 99 groups");
      capture = ++c->ngroups;
      if (!add_name(c, name_at, c->pos - name_at, capture)) return false;
      c->pos++;
    } else if (ch == ':') {
      c->pos++;
    } else if (ch == '=' || ch == '!') {
      return refuse(c, at, "lookaround is not supported");
    } else if (ch == '>') {
      return refuse(c, at, "atomic groups are not supported");
    } else if (ch == '#') {
      while (!at_end(c) && peek(c) != ')') c->pos++;
      if (at_end(c)) return refuse(c, at, "the comment has no closing )");
      c->pos++;
      return leaf(c, NODE_EMPTY, 0, at, out);
    } else {
      u32 flags = c->flags;
      bool negative = false;
      for (;;) {
        if (at_end(c)) return refuse(c, at, "the group has no closing )");
        unsigned char f = peek(c);
        if (f == '-' && !negative) {
          negative = true;
          c->pos++;
        } else if (flag_of(f) != 0) {
          flags = negative ? (flags & ~flag_of(f)) : (flags | flag_of(f));
          c->pos++;
        } else if (f == ':' || f == ')') {
          break;
        } else {
          return refuse(c, c->pos, "unknown flag in (?...); the flags are i, m, s, u and x");
        }
      }
      if (peek(c) == ')') {
        c->pos++;
        c->flags = flags;
        return leaf(c, NODE_EMPTY, 0, at, out);
      }
      c->pos++;
      c->flags = flags;
    }
  } else {
    if (c->ngroups >= GROUP_MAX) return refuse(c, at, "the pattern has more than 99 groups");
    capture = ++c->ngroups;
  }
  u32 body = 0;
  if (!parse_alt(c, parens + 1, &body)) return false;
  if (at_end(c)) return refuse(c, at, "the group has no closing )");
  c->pos++;
  c->flags = saved_flags;
  if (capture == 0) {
    *out = body;
    return true;
  }
  u32 group = new_node(c, NODE_GROUP);
  if (group == 0) return false;
  c->nodes[group].value = capture;
  c->nodes[group].first = body;
  c->nodes[group].nullable = c->nodes[body].nullable;
  *out = group;
  return measure(c, group, (uint64_t)c->nodes[body].size + 2, at);
}

static bool parse_atom (struct compiler *c, u32 parens, u32 *out) {
  size_t at = c->pos;
  unsigned char ch = peek(c);
  switch (ch) {
    case '(':
    c->pos++;
    return parse_group(c, parens, at, out);
    case '[':
    c->pos++;
    return parse_class(c, at, out);
    case '.':
    c->pos++;
    return leaf(c, (c->flags & FLAG_S) != 0 ? NODE_ANY_NEWLINE : NODE_ANY, 0, at, out);
    case '^':
    c->pos++;
    return leaf(c, NODE_ASSERT,
                (c->flags & FLAG_M) != 0 ? ASSERT_BEGIN_LINE : ASSERT_BEGIN_TEXT, at, out);
    case '$':
    c->pos++;
    return leaf(c, NODE_ASSERT,
                (c->flags & FLAG_M) != 0 ? ASSERT_END_LINE : ASSERT_END_TEXT, at, out);
    case '*': case '+': case '?':
    return refuse(c, at, "a repeat operator has nothing to repeat");
    case '{': {
      u32 min = 0, max = 0;
      bool valid = false;
      if (!parse_braces(c, &min, &max, &valid)) return false;
      if (valid) return refuse(c, at, "a repeat operator has nothing to repeat");
      c->pos++;
      return char_node(c, '{', at, out);
    }
    case '\\': {
      c->pos++;
      int kind = ESCAPE_CHAR;
      u32 value = 0;
      c->work.count = 0;
      if (!parse_escape(c, false, &c->work, &kind, &value)) return false;
      if (kind == ESCAPE_ASSERT) {
        if ((value == ASSERT_WORD_UNICODE || value == ASSERT_NOT_WORD_UNICODE) &&
            c->word_class == 0) {
          u32 index;
          if (!add_unicode_shorthand(c, &c->work, 'w') || !add_class(c, &index)) return false;
          c->word_class = index + 1;
        }
        return leaf(c, NODE_ASSERT, value, at, out);
      }
      if (kind == ESCAPE_SET) {
        if ((c->flags & FLAG_I) != 0 && !rset_fold(c, &c->work)) return false;
        return class_of_work(c, at, out);
      }
      return char_node(c, value, at, out);
    }
    default: {
      u32 cp = 0;
      if (!read_char(c, &cp)) return false;
      return char_node(c, cp, at, out);
    }
  }
}

static bool parse_repeat (struct compiler *c, u32 parens, u32 *out) {
  size_t at = c->pos;
  u32 atom = 0;
  if (!parse_atom(c, parens, &atom)) return false;
  skip_blanks(c);
  u32 min = 0, max = 0;
  bool greedy = true, found = false;
  if (!parse_quantifier(c, &min, &max, &greedy, &found)) return false;
  if (!found) {
    *out = atom;
    return true;
  }
  size_t after = c->pos;
  bool again = false;
  u32 min2 = 0, max2 = 0;
  bool greedy2 = true;
  if (!parse_quantifier(c, &min2, &max2, &greedy2, &again)) return false;
  if (again) return refuse(c, after, "a repeat operator cannot follow another; group the first with (?:...)");
  /* A repeat of nothing is nothing. Emitting it would walk `min` copies
   * of each nested repeat, which `(?:(?:){1000}){1000}` makes a long
   * compile while it measures as no instructions at all. */
  if ((min == 1 && max == 1) || c->nodes[atom].size == 0) {
    *out = atom;
    return true;
  }
  u32 node = new_node(c, NODE_REPEAT);
  if (node == 0) return false;
  c->nodes[node].first = atom;
  c->nodes[node].min = min;
  c->nodes[node].max = max;
  c->nodes[node].greedy = greedy;
  bool nullable = c->nodes[atom].nullable;
  c->nodes[node].nullable = min == 0 || nullable;
  *out = node;
  return measure(c, node, repeat_size(min, max, c->nodes[atom].size, nullable), at);
}

/* A concatenation, up to a `|` or `)`. */
static bool parse_cat (struct compiler *c, u32 parens, u32 *out) {
  u32 first = 0, last = 0, count = 0;
  uint64_t size = 0;
  bool nullable = true;
  size_t at = c->pos;
  for (;;) {
    skip_blanks(c);
    if (at_end(c) || peek(c) == '|') break;
    if (peek(c) == ')') {
      if (parens == 0) return refuse(c, c->pos, "there is a ) with no ( before it");
      break;
    }
    u32 item = 0;
    if (!parse_repeat(c, parens, &item)) return false;
    if (first == 0) {
      first = item;
    } else {
      c->nodes[last].next = item;
    }
    last = item;
    size += c->nodes[item].size;
    nullable = nullable && c->nodes[item].nullable;
    count++;
  }
  if (count == 0) return leaf(c, NODE_EMPTY, 0, at, out);
  if (count == 1) {
    *out = first;
    return true;
  }
  u32 node = new_node(c, NODE_CAT);
  if (node == 0) return false;
  c->nodes[node].first = first;
  c->nodes[node].nullable = nullable;
  *out = node;
  return measure(c, node, size, at);
}

static bool parse_alt (struct compiler *c, u32 parens, u32 *out) {
  if (parens > PAREN_MAX) return refuse(c, c->pos, "the groups are nested more than 200 deep");
  u32 first = 0, last = 0, count = 0;
  uint64_t size = 0;
  bool nullable = false;
  size_t at = c->pos;
  for (;;) {
    u32 branch = 0;
    if (!parse_cat(c, parens, &branch)) return false;
    if (first == 0) {
      first = branch;
    } else {
      c->nodes[last].next = branch;
    }
    last = branch;
    size += c->nodes[branch].size;
    nullable = nullable || c->nodes[branch].nullable;
    count++;
    if (!at_end(c) && peek(c) == '|') {
      c->pos++;
      continue;
    }
    break;
  }
  if (count == 1) {
    *out = first;
    return true;
  }
  u32 node = new_node(c, NODE_ALT);
  if (node == 0) return false;
  c->nodes[node].first = first;
  c->nodes[node].nullable = nullable;
  *out = node;
  return measure(c, node, size + 2 * (uint64_t)(count - 1), at);
}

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

/* ---- matching ---- */

struct frame {
  u32 pc;
  u32 level;
  int32_t slot;
  int32_t old;
};

struct thread_list {
  u32 count;
  u32 *pc;
  int32_t *caps;
};

/* What a match needs besides the program: made once for a pattern, since
 * a match is never within another. */
struct scratch {
  u32 nslots;
  /* The stamp of the last list made. It goes on from one match to the
   * next, so the marks are cleared only where it wraps round. */
  u32 stamp;
  u32 *mark;
  struct frame *stack;
  int32_t *current;
  int32_t *best;
  struct thread_list list[2];
  /* Where the caller may stop a match ([`cosmic_regex_test`]): asked with
   * `asked` each LOOK_THREADS threads stepped, and `halted` once it said to. */
  bool (*stopped)(void *asked);
  void *asked;
  size_t stepped;
  bool halted;
};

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
static bool run (const struct program *p, struct scratch *sc,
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

/* Parses `pattern` and emits its program into `c->code`: false with
 * `c->error` set, or `c->out_of_memory`. */
static bool compile_pattern (struct compiler *c, const char *pattern, size_t length,
                             u32 flags) {
  if (length > PATTERN_MAX) return refuse(c, 0, "the pattern is more than 65536 bytes");
  c->source = (const unsigned char *)pattern;
  c->length = length;
  c->flags = flags;
  /* Node 0 stands for none: it is made first, and is never a child. */
  (void)new_node(c, NODE_EMPTY);
  if (c->out_of_memory) return false;
  u32 root = 0;
  if (!parse_alt(c, 0, &root)) return false;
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

/* The bytes of the program `c` built: the header, then its arrays. */
static size_t program_bytes (const struct compiler *c) {
  return sizeof(struct program) + c->ncode * sizeof *c->code +
         c->ncls * sizeof *c->cls + c->nranges * sizeof *c->ranges +
         c->nstates * sizeof *c->states + c->nedges * sizeof *c->edges +
         c->npath * sizeof *c->path;
}

/* Copies the program `c` built into the block `p` of program_bytes. */
static void place_program (struct program *p, const struct compiler *c) {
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

/* The bytes of a match's scratch memory for `p`. A list holds each
 * instruction at most once, and the stack of add_thread a frame for each
 * instruction it enters at each level, and one more. */
static size_t scratch_bytes (const struct program *p) {
  u32 slots = 2 * (p->ngroups + 1);
  size_t ninst = p->ninst;
  return sizeof(struct scratch) + (mark_count(p) + 1) * sizeof(struct frame) +
         mark_count(p) * sizeof(u32) + 2 * (size_t)slots * sizeof(int32_t) +
         2 * (ninst * sizeof(u32) + ninst * slots * sizeof(int32_t));
}

/* Lays out the scratch memory for `p` in the block `sc` of scratch_bytes. */
static void place_scratch (struct scratch *sc, const struct program *p) {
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

/* The flags of `text`, or false where a letter is not one. */
static bool flags_of (const char *text, size_t length, u32 *flags) {
  *flags = 0;
  for (size_t i = 0; i < length; i++) {
    u32 flag = flag_of((unsigned char)text[i]);
    if (flag == 0) return false;
    *flags |= flag;
  }
  return true;
}

/* ---- the C interface, for SQLite's REGEXP ---- */

struct cosmic_regex {
  struct program *program;
  struct scratch *scratch;
};

struct cosmic_regex *cosmic_regex_new (const char *pattern, size_t length,
                                       const char *flags, const char **error,
                                       size_t *error_at) {
  *error = NULL;
  *error_at = 0;
  u32 bits = 0;
  if (!flags_of(flags, strlen(flags), &bits)) {
    *error = "the flags are i, m, s, u and x";
    return NULL;
  }
  struct compiler *c = cosmic_calloc(1, sizeof *c);
  if (c == NULL) return NULL;
  struct cosmic_regex *r = NULL;
  if (compile_pattern(c, pattern, length, bits)) {
    r = cosmic_calloc(1, sizeof *r);
    if (r != NULL) r->program = cosmic_malloc(program_bytes(c));
    if (r != NULL && r->program != NULL) {
      place_program(r->program, c);
      r->scratch = cosmic_malloc(scratch_bytes(r->program));
    }
    if (r != NULL && r->scratch != NULL) {
      place_scratch(r->scratch, r->program);
    } else {
      cosmic_regex_free(r);
      r = NULL;
    }
  } else if (!c->out_of_memory) {
    *error = c->error;
    *error_at = c->error_at;
  }
  release_compiler(c);
  return r;
}

int cosmic_regex_test (struct cosmic_regex *r, const char *text, size_t length,
                       bool (*stopped)(void *asked), void *asked) {
  struct scratch *sc = r->scratch;
  sc->stopped = stopped;
  sc->asked = asked;
  sc->halted = false;
  bool found = run(r->program, sc, (const unsigned char *)text, length, 0, 0);
  return sc->halted ? -1 : found;
}

void cosmic_regex_free (struct cosmic_regex *r) {
  if (r == NULL) return;
  cosmic_free(r->program);
  cosmic_free(r->scratch);
  cosmic_free(r);
}

/* ---- the Lua binding ---- */

/* Pushes nil, a message and the 1-based byte the message is about, or
 * raises where the compile ran out of memory. */
static int refusal (lua_State *L, const struct compiler *c) {
  if (c->out_of_memory || c->error == NULL) return luaL_error(L, "not enough memory");
  lua_pushnil(L);
  lua_pushstring(L, c->error);
  lua_pushinteger(L, (lua_Integer)c->error_at + 1);
  return 3;
}

static int regex_compile (lua_State *L) {
  size_t length, flag_length;
  const char *pattern = luaL_checklstring(L, 1, &length);
  const char *flag_text = luaL_optlstring(L, 2, "", &flag_length);
  u32 flags = 0;
  luaL_argcheck(L, flags_of(flag_text, flag_length, &flags), 2, "the flags are i, m, s, u and x");
  struct cosmic_guard *guard = cosmic_guard_push(L, release_compiler);
  struct compiler *c = cosmic_calloc(1, sizeof *c);
  if (c == NULL) return luaL_error(L, "not enough memory");
  guard->resource = c;
  if (!compile_pattern(c, pattern, length, flags)) return refusal(L, c);
  struct program *p = lua_newuserdatauv(L, program_bytes(c), 1);
  place_program(p, c);
  luaL_setmetatable(L, PROGRAM_TYPE);
  lua_pushinteger(L, c->ngroups);
  lua_createtable(L, 0, (int)c->nnames);
  for (size_t i = 0; i < c->nnames; i++) {
    lua_pushlstring(L, pattern + c->names[i].at, c->names[i].length);
    lua_pushinteger(L, c->names[i].index);
    lua_settable(L, -3);
  }
  return 3;
}

/* The scratch memory of the program at `index`, made at the first
 * match and kept as the program's user value, which nothing else sets
 * (cosmic gives Lua no debug.setuservalue): so the pointer the program
 * holds lives as long as it. */
static struct scratch *scratch_of (lua_State *L, int index, struct program *p) {
  if (p->scratch != NULL) return p->scratch;
  index = lua_absindex(L, index);
  struct scratch *sc = lua_newuserdatauv(L, scratch_bytes(p), 0);
  place_scratch(sc, p);
  lua_setiuservalue(L, index, 1);
  p->scratch = sc;
  return sc;
}

/* The subject and the 0-based offset to search from, of the arguments at
 * 2 (the text) and 3 (`init`: 1-based, negative counts from the end); false
 * where `init` is past the end. */
static bool subject_of (lua_State *L, const unsigned char **s, size_t *n, size_t *from) {
  *s = (const unsigned char *)luaL_checklstring(L, 2, n);
  lua_Integer init = luaL_optinteger(L, 3, 1);
  if (*n >= (size_t)INT32_MAX) luaL_error(L, "the text is 2 GiB or more");
  if (init < 0) {
    init = (lua_Integer)*n + init + 1;
    if (init < 1) init = 1;
  } else if (init == 0) {
    init = 1;
  }
  if (init > (lua_Integer)*n + 1) return false;
  *from = (size_t)init - 1;
  return true;
}

/* test(program, text, init): whether there is a match at or after byte
 * `init`. */
static int program_test (lua_State *L) {
  struct program *p = luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  bool found = false;
  if (subject_of(L, &s, &n, &from)) {
    found = run(p, scratch_of(L, 1, p), s, n, from, 0);
  }
  lua_pushboolean(L, found);
  return 1;
}

/* The first match of `p` in `s` at or after the offset `from`, into
 * `sc->best`; false where there is none. An empty match at the offset
 * `after` (0-based; -1 for none) is passed over and the search goes on
 * from the next character, as a loop over every match must. */
static bool next_match (const struct program *p, struct scratch *sc,
                        const unsigned char *s, size_t n, size_t from, lua_Integer after) {
  for (;;) {
    if (!run(p, sc, s, n, from, sc->nslots)) return false;
    size_t start = (size_t)sc->best[0], stop = (size_t)sc->best[1];
    if (start != stop || after < 0 || (lua_Integer)start != after) return true;
    if (start >= n) return false;
    u32 skipped;
    from = start + subject_char(s + start, n - start, &skipped);
  }
}

/* Pushes the match in `sc->best` as exec returns it. */
static int push_match (lua_State *L, const struct scratch *sc) {
  u32 nslots = sc->nslots;
  lua_pushinteger(L, (lua_Integer)sc->best[0] + 1);
  lua_pushinteger(L, (lua_Integer)sc->best[1]);
  if (nslots <= 2) return 2;
  /* A list only where there are groups: a table is most of the cost of a
   * short match. */
  int32_t best[2 * (GROUP_MAX + 1)];
  /* Copied first: making the table can run a finalizer, which could
   * search with the same pattern. */
  memcpy(best, sc->best, nslots * sizeof *best);
  lua_createtable(L, (int)nslots - 2, 0);
  for (u32 k = 2; k < nslots; k += 2) {
    int32_t start = best[k], stop = best[k + 1];
    bool took = start >= 0 && stop >= start;
    lua_pushinteger(L, took ? (lua_Integer)start + 1 : 0);
    lua_rawseti(L, -2, (lua_Integer)k - 1);
    lua_pushinteger(L, took ? (lua_Integer)stop : 0);
    lua_rawseti(L, -2, (lua_Integer)k);
  }
  return 3;
}

/* exec(program, text, init, after): the first match at or after byte
 * `init`, or nil: its start and stop (1-based, the stop the last byte)
 * and, where the pattern has groups, a list of the start and stop of each
 * group (0 for both of a group that took no part). An empty match at the
 * offset `after` (0-based; -1 for none) is passed over, as next_match
 * says. */
static int program_exec (lua_State *L) {
  struct program *p = luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  lua_Integer after = luaL_optinteger(L, 4, -1);
  if (!subject_of(L, &s, &n, &from)) {
    lua_pushnil(L);
    return 1;
  }
  struct scratch *sc = scratch_of(L, 1, p);
  if (!next_match(p, sc, s, n, from, after)) {
    lua_pushnil(L);
    return 1;
  }
  return push_match(L, sc);
}

/* The next match of an iterator each made, as exec returns it, or nil
 * after the last. Upvalues: the program, the text, the 0-based offset to
 * search from (-1 once the matches are done) and the offset where the
 * last match ended (-1 before the first). One call is one match: the
 * state stays here, not in a Lua closure around exec, which a loop over
 * thousands of short matches would pay for at each. */
static int each_next (lua_State *L) {
  lua_Integer from = lua_tointeger(L, lua_upvalueindex(3));
  if (from < 0) {
    lua_pushnil(L);
    return 1;
  }
  struct program *p = lua_touserdata(L, lua_upvalueindex(1));
  size_t n;
  const unsigned char *s = (const unsigned char *)lua_tolstring(L, lua_upvalueindex(2), &n);
  struct scratch *sc = scratch_of(L, lua_upvalueindex(1), p);
  if (!next_match(p, sc, s, n, (size_t)from, lua_tointeger(L, lua_upvalueindex(4)))) {
    lua_pushinteger(L, -1);
    lua_replace(L, lua_upvalueindex(3));
    lua_pushnil(L);
    return 1;
  }
  lua_pushinteger(L, sc->best[1]);
  lua_copy(L, -1, lua_upvalueindex(3));
  lua_replace(L, lua_upvalueindex(4));
  return push_match(L, sc);
}

/* each(program, text, init): a function that returns, at each call, the
 * next match at or after byte `init` as exec returns it, none
 * overlapping, and nil after the last; an empty match where the last one
 * ended is passed over. */
static int program_each (lua_State *L) {
  luaL_checkudata(L, 1, PROGRAM_TYPE);
  const unsigned char *s;
  size_t n, from;
  bool any = subject_of(L, &s, &n, &from);
  lua_settop(L, 2);
  lua_pushinteger(L, any ? (lua_Integer)from : -1);
  lua_pushinteger(L, -1);
  lua_pushcclosure(L, each_next, 4);
  return 1;
}

static const luaL_Reg program_methods[] = {
  {"each", program_each},
  {"exec", program_exec},
  {"test", program_test},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"compile", regex_compile},
  {NULL, NULL},
};

int cosmic_open_regex (lua_State *L) {
  cosmic_metatable(L, PROGRAM_TYPE, NULL, NULL, program_methods);
  luaL_newlib(L, module);
  return 1;
}
