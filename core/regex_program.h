/* A compiled pattern and the scratch memory of a match: what the files of
 * the regex engine share. regex_parse.c and regex_compile.c build a
 * program, regex_match.c runs it, and regex.c opens it to Lua and SQLite. */

#ifndef COSMIC_REGEX_PROGRAM_H
#define COSMIC_REGEX_PROGRAM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "chars.h"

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

typedef uint32_t u32;

/* The character of the subject at `s`, which is read as UTF-8
 * (core/chars.h): U+FFFD, a byte wide, for a byte that does not start a
 * well-formed sequence. */
static inline size_t subject_char (const unsigned char *s, size_t n, u32 *cp) {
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
  /* Where the caller may stop a match (`cosmic_regex_test` of regex.h): asked with
   * `asked` each LOOK_THREADS threads stepped, and `halted` once it said to. */
  bool (*stopped)(void *asked);
  void *asked;
  size_t stepped;
  bool halted;
};

/* The bytes of a match's scratch memory for `p`. */
size_t cosmic_regex_scratch_bytes (const struct program *p);

/* Lays out the scratch memory for `p` in the block `sc` of
 * cosmic_regex_scratch_bytes. */
void cosmic_regex_place_scratch (struct scratch *sc, const struct program *p);

/* Searches `s` from offset `from` for the first match, of the earliest
 * start and of its alternatives the first the pattern lists. With `nslots`
 * zero it only says whether there is one; else it leaves the offsets of the
 * first `nslots` captures in `sc->best`. */
bool cosmic_regex_run (const struct program *p, struct scratch *sc,
                       const unsigned char *s, size_t n, size_t from, u32 nslots);

#endif
