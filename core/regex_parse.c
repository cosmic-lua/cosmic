/* The parser of the regex engine: a pattern to a tree. */

#include "regex_compile.h"

#include <stdlib.h>
#include <string.h>

#include "memory.h"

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

bool cosmic_regex_grow (void **field, size_t *capacity, size_t need, size_t size,
                        struct compiler *c) {
  void *block = *field;
  bool ok = grow(&block, capacity, need, size);
  *field = block;
  if (!ok) c->out_of_memory = true;
  return ok;
}

void cosmic_regex_release (void *resource) {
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
  if (!cosmic_regex_grow((void **)&set->range, &set->capacity, set->count + 1,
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

/* The flags of `text`, or false where a letter is not one. */
bool cosmic_regex_flags (const char *text, size_t length, u32 *flags) {
  *flags = 0;
  for (size_t i = 0; i < length; i++) {
    u32 flag = flag_of((unsigned char)text[i]);
    if (flag == 0) return false;
    *flags |= flag;
  }
  return true;
}

bool cosmic_regex_parse (struct compiler *c, u32 *root) {
  /* Node 0 stands for none: it is made first, and is never a child. */
  (void)new_node(c, NODE_EMPTY);
  if (c->out_of_memory) return false;
  return parse_alt(c, 0, root);
}
