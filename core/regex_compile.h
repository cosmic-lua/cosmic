/* The compiler of the regex engine: a pattern is parsed to a tree
 * (regex_parse.c), which is emitted as a program (regex_compile.c). */

#ifndef COSMIC_REGEX_COMPILE_H
#define COSMIC_REGEX_COMPILE_H

#include "regex_program.h"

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

/* Makes room in `*field`, an array of `*capacity` entries of `size` bytes,
 * for `need` of them, or marks `c` out of memory and returns false. */
bool cosmic_regex_grow (void **field, size_t *capacity, size_t need, size_t size,
                        struct compiler *c);

/* Makes room for `need` entries of the array `field` (whose capacity is
 * `field_capacity`) in the compiler, or marks it out of memory. */
#define ENSURE(c, field, field_capacity, need)                               \
  (cosmic_regex_grow((void **)&(c)->field, &(c)->field_capacity, (need),     \
                     sizeof *(c)->field, (c)))

/* Notes what is wrong with the pattern, and where, unless something
 * already was; always false. */
static inline bool refuse (struct compiler *c, size_t at, const char *message) {
  if (c->error == NULL && !c->out_of_memory) {
    c->error = message;
    c->error_at = at;
  }
  return false;
}

/* Frees `resource`, a struct compiler, and what it holds. */
void cosmic_regex_release (void *resource);

/* The flags of `text`, or false where a letter is not one. */
bool cosmic_regex_flags (const char *text, size_t length, u32 *flags);

/* Parses the pattern of `c` to a tree, its root in `*root`: false with
 * `c->error` set, or `c->out_of_memory`. */
bool cosmic_regex_parse (struct compiler *c, u32 *root);

/* Parses `pattern` and emits its program into `c->code`: false with
 * `c->error` set, or `c->out_of_memory`. */
bool cosmic_regex_compile (struct compiler *c, const char *pattern, size_t length,
                           u32 flags);

/* The bytes of the program `c` built: the header, then its arrays. */
size_t cosmic_regex_program_bytes (const struct compiler *c);

/* Copies the program `c` built into the block `p` of
 * cosmic_regex_program_bytes. */
void cosmic_regex_place_program (struct program *p, const struct compiler *c);

#endif
