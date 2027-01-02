/* Makes the root of an unveiled or offline child ready: the paths it
 * shows, the names they are bound at and the links it makes. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#include "fail.h"
#include "fault.h"
#include "memory.h"
#include "process.h"
#include "sandbox.h"
#include "syscalls.h"
#include "spawn_options.h"

/* Frees what [`resolve_root`] made of `r`. */
void free_root (struct spawn_root *r) {
  cosmic_free(r->resolved);
  r->resolved = NULL;
  cosmic_free(r->link_places);
  r->link_places = r->link_targets = NULL;
  cosmic_free(r->link_text);
  r->link_text = NULL;
  r->link_count = 0;
}

#if defined(__linux__)
/* Only Linux builds a root: the helpers that make one ready are compiled
 * for it alone, so another host's core has none that no test can enter. */

/* The links [`host_links`] gathers: each place and where it leads, as
 * offsets into one growing block of text. */
struct link_list {
  char *text;
  size_t used, room;
  size_t *at;
  int count, slots;
};

/* Adds the link `place` -> `target` to `list`, growing it. Returns 0 or
 * ENOMEM. */
static int add_link (struct link_list *list, const char *place, const char *target) {
  size_t place_length = strlen(place), target_length = strlen(target);
  size_t need = place_length + target_length + 2;
  if (list->text == NULL || list->used + need > list->room) {
    size_t room = list->room == 0 ? 1024 : list->room;
    while (list->used + need > room) room *= 2;
    char *grown = cosmic_realloc(list->text, room);
    if (grown == NULL) return ENOMEM;
    list->text = grown;
    list->room = room;
  }
  if (list->at == NULL || list->count == list->slots) {
    int more = list->slots == 0 ? 16 : list->slots * 2;
    size_t *grown = cosmic_realloc(list->at, (size_t)more * 2 * sizeof *grown);
    if (grown == NULL) return ENOMEM;
    list->at = grown;
    list->slots = more;
  }
  list->at[2 * list->count] = list->used;
  memcpy(list->text + list->used, place, place_length + 1);
  list->used += place_length + 1;
  list->at[2 * list->count + 1] = list->used;
  memcpy(list->text + list->used, target, target_length + 1);
  list->used += target_length + 1;
  list->count++;
  return 0;
}

/* The first of `names`, `count` of them sorted, that is `name` or sorts
 * after it: its index, or `count`. */
static size_t first_from (const char *const *names, size_t count, const char *name) {
  size_t low = 0, high = count;
  while (low < high) {
    size_t middle = low + (high - low) / 2;
    if (strcmp(names[middle], name) < 0) low = middle + 1;
    else high = middle;
  }
  return low;
}

/* Whether an unveiled path placed at a name of its own (`at`), one of
 * `names`, `count` of them sorted, is at `place` or beneath it, where the
 * root makes a directory for that bind and so can make no link. */
static bool holds_an_at (const char *const *names, size_t count, const char *place) {
  size_t found = first_from(names, count, place);
  if (found < count && strcmp(names[found], place) == 0) return true;
  /* Names beneath it need not follow it at once: `/a!` sorts between
   * `/a` and `/a/b`. */
  char beneath[PATH_MAX + 1];
  size_t length = strlen(place);
  if (length >= PATH_MAX) return false;
  memcpy(beneath, place, length);
  memcpy(beneath + length, "/", 2);
  found = first_from(names, count, beneath);
  return found < count && strncmp(names[found], beneath, length + 1) == 0;
}

/* Whether `place` is a link the root does not mirror: one at a name the
 * root makes of its own (/tmp, /dev's links into /proc), or in
 * procfs, whose links lead to the parent's processes. */
static int unmirrored (const char *place) {
  static const char *const own[] = { "/tmp", "/dev/fd", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/proc" };
  for (size_t i = 0; i < sizeof own / sizeof own[0]; i++)
    if (strcmp(place, own[i]) == 0) return 1;
  return strncmp(place, "/proc/", 6) == 0;
}

/* Orders two links' places, by name (`r->link_places` sorted along with
 * where each leads). */
static int compare_links (const void *a, const void *b) {
  const char *const *x = a, *const *y = b;
  return strcmp(x[0], y[0]);
}

/* The links the root makes so each name an unveiled path was given
 * resolves there as it does on the host: each link the name passes
 * through, at the place the host has it, to where it leads (resolved, so
 * a link made later in the chain, or one the host swaps, does not move
 * it). A lookup of any name beneath a link goes through it as on the
 * host, so a program that refuses a link where it expects a directory (a
 * portable launcher's cache, named through a link above it) finds the
 * directory. A link the root does not mirror ([`unmirrored`]), one where
 * a bind at a name of its own (`at`) is or is beneath, or a chain past 40
 * links, is not mirrored: the name as far as it was followed is linked
 * whole to the path's resolution (past 40, through a link made already,
 * which `make_link` then skips: the name is not served, as before). Each place is a name with no
 * link above it, so no link is made through another; one place many
 * names pass is made once, the links sorted by place. Returns 0, or the
 * errno it failed with. */
static int host_links (const struct spawn_options *o, struct spawn_root *r) {
  struct link_list list = { NULL, 0, 0, NULL, 0, 0 };
  int failure = 0;
  char current[PATH_MAX], place[PATH_MAX], led[PATH_MAX], next[PATH_MAX];
  /* The names binds are placed at (`at`), sorted once, so a start with
   * thousands of grants does not compare every link with every one. */
  size_t at_count = 0;
  const char **at_names = cosmic_malloc((size_t)o->unveil_count * sizeof *at_names);
  if (at_names == NULL) return ENOMEM;
  for (int i = 0; i < o->unveil_count; i++) {
    if (o->unveiled_at[i] != NULL) at_names[at_count++] = o->unveiled_at[i];
  }
  qsort(at_names, at_count, sizeof *at_names, compare_names);
  for (int i = 0; !failure && i < o->unveil_count; i++) {
    const char *given = r->given_names[i];
    if (given == NULL) continue;
    snprintf(current, sizeof current, "%s", given);
    int whole = 1;
    for (int hops = 0; !failure && hops < 40; hops++) {
      size_t length = strlen(current);
      memcpy(place, current, length + 1);
      size_t n = 1;
      int found = 0;
      for (; n <= length; n++) {
        if (current[n] != '/' && current[n] != '\0') continue;
        place[n] = '\0';
        struct stat st;
        if (lstat(place, &st) == 0 && S_ISLNK(st.st_mode)) {
          found = 1;
          break;
        }
        place[n] = current[n];
      }
      if (!found) {
        /* No link left: the name is the path's resolution, which the root places. */
        whole = strcmp(current, r->resolved_paths[i]) != 0;
        break;
      }
      /* The root makes its own /tmp, its own /dev links into
       * /proc, and a directory for a bind at a name of its own: no link
       * can stand there. A link into procfs (/proc/self, /dev/fd) leads to
       * the parent's pid, which the child's own procfs does not have. */
      if (unmirrored(place) || holds_an_at(at_names, at_count, place)) break;
      if (realpath(place, led) == NULL) {
        failure = errno;
        break;
      }
      failure = add_link(&list, place, led);
      const char *rest = current + n;
      int made = snprintf(next, sizeof next, "%s%s", strcmp(led, "/") == 0 && rest[0] != '\0' ? "" : led, rest);
      if (!failure && (made < 0 || (size_t)made >= sizeof next)) failure = ENAMETOOLONG;
      if (!failure) memcpy(current, next, strlen(next) + 1);
    }
    if (!failure && whole) failure = add_link(&list, current, r->resolved_paths[i]);
  }
  cosmic_free(at_names);
  /* Each pair is a place and where it leads, side by side, so a sort by
   * place keeps them together. */
  char **linked = NULL;
  if (!failure && list.count > 0 && list.at != NULL && list.text != NULL) {
    linked = cosmic_malloc((size_t)list.count * 2 * sizeof *linked);
    if (linked == NULL) failure = ENOMEM;
  }
  if (!failure && linked != NULL) {
    for (int i = 0; i < list.count; i++) {
      linked[2 * i] = list.text + list.at[2 * i];
      linked[2 * i + 1] = list.text + list.at[2 * i + 1];
    }
    qsort(linked, (size_t)list.count, 2 * sizeof *linked, compare_links);
    r->link_places = cosmic_malloc((size_t)list.count * 2 * sizeof *r->link_places);
    if (r->link_places == NULL) failure = ENOMEM;
  }
  if (!failure && linked != NULL && r->link_places != NULL) {
    r->link_targets = r->link_places + list.count;
    int kept = 0;
    for (int i = 0; i < list.count; i++) {
      if (kept > 0 && strcmp(r->link_places[kept - 1], linked[2 * i]) == 0) continue;
      r->link_places[kept] = linked[2 * i];
      r->link_targets[kept] = linked[2 * i + 1];
      kept++;
    }
    r->link_count = kept;
  }
  cosmic_free(linked);
  cosmic_free(list.at);
  r->link_text = list.text;
  return failure;
}

/* A name a path is placed at in the root, and which path: the order
 * they are placed in. */
struct placed_name {
  const char *name;
  int index;
};

/* By name, and one placed at another's name after it, which covers it. */
static int compare_placed_names (const void *a, const void *b) {
  const struct placed_name *x = a, *y = b;
  int order = strcmp(x->name, y->name);
  return order != 0 ? order : (x->index > y->index) - (x->index < y->index);
}

/* The path placed at the directory `name`, among `placed`, `count` of
 * them sorted: the last placed there, or -1. */
static int placed_at (const struct placed_name *placed, int count, const char *name) {
  int low = 0, high = count;
  while (low < high) {
    int middle = low + (high - low) / 2;
    if (strcmp(placed[middle].name, name) <= 0) low = middle + 1;
    else high = middle;
  }
  return low > 0 && strcmp(placed[low - 1].name, name) == 0 ? placed[low - 1].index : -1;
}

/* The placed path that shows the directory `name` is in: the one placed
 * at its nearest directory above, or, with `itself`, at `name`; -1 where
 * the root's own directories hold it. */
static int shown_by (const struct placed_name *placed, int count, const char *name, bool itself) {
  char prefix[PATH_MAX];
  size_t length = strlen(name);
  if (length >= sizeof prefix) return -1;
  memcpy(prefix, name, length + 1);
  int found = itself ? placed_at(placed, count, prefix) : -1;
  for (size_t n = length; found < 0 && n-- > 1;) {
    if (prefix[n] != '/') continue;
    prefix[n] = '\0';
    found = placed_at(placed, count, prefix);
  }
  return found < 0 && length > 1 ? placed_at(placed, count, "/") : found;
}

/* Whether the path `from`, bound at `at`, shows `path` at `name`, a name
 * beneath `at`: whether the rest of each is the same. */
static bool shows (const char *from, const char *at, const char *path, const char *name) {
  /* `/` ends in the slash that parts it from what is beneath it. */
  size_t above = strcmp(from, "/") == 0 ? 0 : strlen(from);
  size_t over = strcmp(at, "/") == 0 ? 0 : strlen(at);
  return strncmp(path, from, above) == 0 && path[above] == '/' && strcmp(path + above, name + over) == 0;
}

/* What the placed paths, whose names are sorted once here so a start
 * with thousands of grants does not compare every name with every path,
 * say of the names among them. A link whose place one holds -- the path
 * itself, or a directory above it (`/` holds every name) -- is dropped:
 * the path shows the host's own there already (core/sandbox_root.c's
 * `build_root`). And a path whose name another placed above it shows it at
 * already ([`shows`]) is marked (core/sandbox.h's `shown`). So is one
 * that a writable path placed above it gives more than its own bind does
 * (`held`), a cap's bind among them: the directories between the two are
 * made mount points (core/sandbox_root.c's `hold_way`), and so are those
 * above the upper path, where another writable one is above it. One of
 * some other directory, placed there, is not held: what the upper path
 * has at that name on the host is the upper path's to give. Nor is one
 * flagged `movable`. Returns 0
 * or ENOMEM. */
static int settle_names (const struct spawn_options *o, struct spawn_root *r) {
  struct placed_name *placed = cosmic_malloc((size_t)o->unveil_count * sizeof *placed);
  if (placed == NULL) return ENOMEM;
  for (int i = 0; i < o->unveil_count; i++) {
    placed[i].name = o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i];
    placed[i].index = i;
  }
  qsort(placed, (size_t)o->unveil_count, sizeof *placed, compare_placed_names);
  for (int i = 0; i < o->unveil_count; i++) {
    const char *name = o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i];
    int by = shown_by(placed, o->unveil_count, name, false);
    r->resolved_ids[i].shown =
      by >= 0 && shows(r->resolved_paths[by],
                       o->unveiled_at[by] != NULL ? o->unveiled_at[by] : r->resolved_paths[by],
                       r->resolved_paths[i], name);
    r->resolved_ids[i].by = by;
    r->resolved_ids[i].held = r->resolved_ids[i].holds = false;
  }
  /* A path is placed after the one above it, so each is met here once every
   * path beneath it has been. */
  for (int i = o->unveil_count; i-- > 0;) {
    struct sandbox_file_id *id = &r->resolved_ids[i];
    if (id->by < 0) continue;
    bool less = !o->unveiled_writable[i] || (o->unveiled_noexec[i] && !o->unveiled_noexec[id->by]);
    /* At its own name, or where the upper path shows it. */
    bool own = o->unveiled_at[i] == NULL || id->shown || o->unveiled_over[i];
    id->held = id->holds || (less && own && !o->unveiled_movable[i]);
    if (id->held) r->resolved_ids[id->by].holds = true;
    /* Nothing is moved in a path that is not writable, though it may be with
     * one that is above it. */
    if (!o->unveiled_writable[id->by]) id->held = false;
  }
  int kept = 0;
  for (int i = 0; i < r->link_count; i++) {
    if (shown_by(placed, o->unveil_count, r->link_places[i], true) >= 0) continue;
    r->link_places[kept] = r->link_places[i];
    r->link_targets[kept] = r->link_targets[i];
    kept++;
  }
  r->link_count = kept;
  cosmic_free(placed);
  return 0;
}

/* One unveiled path's place in the root: the name it is placed at (its
 * `at`, or its resolution) and that name's length, and where it was
 * given, so a sort by length keeps the given order among equals. */
struct placed_order {
  size_t length;
  int index;
};

static int compare_placed (const void *a, const void *b) {
  const struct placed_order *x = a, *y = b;
  if (x->length != y->length) return x->length < y->length ? -1 : 1;
  return (x->index > y->index) - (x->index < y->index);
}

/* Moves the `count` elements of `size` bytes at `items` to the order
 * `order` gives, through `scratch`, which holds them all. */
static void permute (void *items, size_t size, const struct placed_order *order, int count, void *scratch) {
  char *from = items, *to = scratch;
  for (int i = 0; i < count; i++) memcpy(to + (size_t)i * size, from + (size_t)order[i].index * size, size);
  memcpy(items, scratch, (size_t)count * size);
}

/* Each unveiled path with no link or `..` left in it, and the name it was
 * given where that differs (less a trailing slash), in one block of their
 * own lengths (`r->resolved`); then every path in the order it is placed,
 * a shorter first, so one placed inside another lands on top of it. Each
 * path is resolved once, and the order is a sort of cached lengths, so a
 * start with thousands of grants does neither for every pair. Returns 0,
 * or the errno it failed with. */
static int resolve_unveiled (struct spawn_options *o, struct spawn_root *r) {
  int count = o->unveil_count;
  size_t used = 0, room = (size_t)count * 64;
  size_t *at = cosmic_malloc((size_t)count * 2 * sizeof *at);
  char *block = cosmic_malloc(room);
  if (at == NULL || block == NULL) {
    cosmic_free(at);
    cosmic_free(block);
    return ENOMEM;
  }
  r->resolved = block;
  /* A path is reached by no link that leaves the directory it is in, nor
   * by any link that leaves a writable grant it is beneath
   * (core/sandbox_rules.c's `cosmic_grant_open`): a program held to one,
   * now or by an earlier start, may have planted it, and the bind would
   * show what it names. One with a descriptor is bound from that. */
  struct grant_writer *writers = cosmic_malloc(2 * (size_t)(count > 0 ? count : 1) * sizeof *writers);
  if (writers == NULL) {
    cosmic_free(at);
    return ENOMEM;
  }
  struct grant_set set;
  if (cosmic_grant_writers(o->unveiled, (const unsigned *)o->unveiled_writable, 1, 1, count, writers, &set) != 0) {
    cosmic_free(writers);
    cosmic_free(at);
    return ENOMEM;
  }
  struct grant_walk *cache = cosmic_malloc(sizeof *cache);
  if (cache == NULL) {
    cosmic_grant_set_free(&set);
    cosmic_free(writers);
    cosmic_free(at);
    return ENOMEM;
  }
  cache->fd = -1;
  int failure = 0;
  for (int i = 0; !failure && i < count; i++) {
    char real[PATH_MAX];
    ssize_t got = -1;
    int above;
    int held = o->unveiled_fd[i] >= 0 ? -1 : cosmic_grant_open(o->unveiled, &set, i, &above, real, NULL, cache);
    if (held < 0 && o->unveiled_fd[i] < 0) {
      failure = errno != 0 ? errno : EIO;
      break;
    }
    /* Passed once per path, as it was walked: a test moves a directory on
     * its way here, before the path's name is used again. */
    (void)COSMIC_FAULT("grant_walked");
    /* The real path is the one the walk reached by its names
     * (`cosmic_grant_open`), not resolved again by name, nor read from
     * the reached descriptor's /proc name after the walk: a program a
     * writer held may rename a directory on the way between the two,
     * which would place the bind where it chose -- over another grant's
     * name, say. And the file it reached, which the bind at that name must
     * still show (core/sandbox_root.c's `build_root`): the walked one's,
     * or the file a given descriptor holds. */
    struct stat reached;
    if (fstat(held >= 0 ? held : o->unveiled_fd[i], &reached) != 0) {
      failure = errno;
      if (held >= 0) close(held);
      break;
    }
    r->resolved_ids[i].dev = reached.st_dev;
    r->resolved_ids[i].ino = reached.st_ino;
    r->resolved_ids[i].checked = 1;
    if (held >= 0) {
      close(held);
      got = (ssize_t)strlen(real);
    }
    if (got > 0 && (size_t)got < sizeof real) {
      real[got] = '\0';
    } else if (realpath(o->unveiled[i], real) == NULL) {
      failure = errno != 0 ? errno : EIO;
      break;
    }
    size_t real_length = strlen(real);
    size_t n = strlen(o->unveiled[i]);
    while (n > 1 && o->unveiled[i][n - 1] == '/') n--;
    if (n >= PATH_MAX) {
      failure = ENAMETOOLONG;
      break;
    }
    if (used + real_length + n + 2 > room) {
      while (used + real_length + n + 2 > room) room *= 2;
      char *grown = cosmic_realloc(r->resolved, room);
      if (grown == NULL) {
        failure = ENOMEM;
        break;
      }
      r->resolved = grown;
    }
    at[2 * i] = used;
    memcpy(r->resolved + used, real, real_length + 1);
    used += real_length + 1;
    at[2 * i + 1] = used;
    memcpy(r->resolved + used, o->unveiled[i], n);
    r->resolved[used + n] = '\0';
    used += n + 1;
  }
  if (cache->fd >= 0) close(cache->fd);
  cosmic_free(cache);
  cosmic_grant_set_free(&set);
  cosmic_free(writers);
  if (failure) {
    cosmic_free(at);
    return failure;
  }
  for (int i = 0; i < count; i++) {
    r->resolved_paths[i] = r->resolved + at[2 * i];
    char *name = r->resolved + at[2 * i + 1];
    r->given_names[i] = o->unveiled_at[i] == NULL && plain_name(name) && strcmp(name, r->resolved_paths[i]) != 0
                          ? name : NULL;
  }
  cosmic_free(at);
  struct placed_order *order = cosmic_malloc((size_t)count * sizeof *order);
  void *scratch = cosmic_malloc((size_t)count * (sizeof(char *) > sizeof(struct sandbox_file_id)
                                             ? sizeof(char *) : sizeof(struct sandbox_file_id)));
  if (order == NULL || scratch == NULL) {
    cosmic_free(order);
    cosmic_free(scratch);
    return ENOMEM;
  }
  for (int i = 0; i < count; i++) {
    order[i].length = strlen(o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i]);
    order[i].index = i;
  }
  qsort(order, (size_t)count, sizeof *order, compare_placed);
  permute(r->resolved_paths, sizeof *r->resolved_paths, order, count, scratch);
  permute(r->given_names, sizeof *r->given_names, order, count, scratch);
  permute(r->resolved_ids, sizeof *r->resolved_ids, order, count, scratch);
  permute(o->unveiled_at, sizeof *o->unveiled_at, order, count, scratch);
  permute(o->unveiled_writable, sizeof *o->unveiled_writable, order, count, scratch);
  permute(o->unveiled_noexec, sizeof *o->unveiled_noexec, order, count, scratch);
  permute(o->unveiled_idmap, sizeof *o->unveiled_idmap, order, count, scratch);
  permute(o->unveiled_over, sizeof *o->unveiled_over, order, count, scratch);
  permute(o->unveiled_movable, sizeof *o->unveiled_movable, order, count, scratch);
  permute(o->unveiled_fd, sizeof *o->unveiled_fd, order, count, scratch);
  cosmic_free(order);
  cosmic_free(scratch);
  return 0;
}

/* Marks in `marks` each unveiled path (resolved, `resolved_paths`) that a
 * `u` grant names once resolved: the socket a bind may show. Each `u`
 * grant is resolved once and the resolutions sorted, so the marking is a
 * lookup per path, not a resolution per pair. A grant that does not
 * resolve marks nothing. Returns 0 or ENOMEM. */
int mark_unix_binds (const struct spawn_options *o, char *const *resolved_paths, int *marks) {
  int found = 0;
  for (int j = 0; j < o->grant_count; j++) found += (o->grant_letters[j] & GRANT_UNIX) != 0;
  if (found == 0 || o->unveil_count == 0) return 0;
  char **reals = cosmic_calloc((size_t)found, sizeof *reals);
  if (reals == NULL) return ENOMEM;
  int count = 0, failure = 0;
  for (int j = 0; !failure && j < o->grant_count; j++) {
    char real[PATH_MAX];
    if (!(o->grant_letters[j] & GRANT_UNIX) || realpath(o->grant_paths[j], real) == NULL) continue;
    size_t length = strlen(real) + 1;
    reals[count] = cosmic_malloc(length);
    if (reals[count] == NULL) {
      failure = ENOMEM;
    } else {
      memcpy(reals[count], real, length);
      count++;
    }
  }
  if (!failure) {
    qsort(reals, (size_t)count, sizeof *reals, compare_names);
    for (int i = 0; i < o->unveil_count; i++) {
      const char *key = resolved_paths[i];
      if (count > 0 && bsearch(&key, reals, (size_t)count, sizeof *reals, compare_names) != NULL) marks[i] = 1;
    }
  }
  for (int i = 0; i < count; i++) cosmic_free(reals[i]);
  cosmic_free(reals);
  return failure;
}

/* What an unveiled child resolves in a root of its own is resolved here
 * first, while this process's filesystem is still the one its names
 * mean: each unveiled path with no link or `..` left in it, a shorter
 * before a longer so one inside another lands on top of it; the directory
 * to run in made absolute from this one's, and the program from that directory; and an
 * empty directory to build the root on. Made last, after everything
 * that can fail. Returns 0, or the errno it failed with, having freed
 * what it made (`r->root_dir` is then empty). `*path_given` and
 * `*cwd_given` are pointed at `r`'s copies where they are made absolute. */
int resolve_root (const char **path_given, const char **cwd_given, struct spawn_options *o,
                         struct spawn_root *r) {
  const char *path = *path_given, *cwd = *cwd_given;
  int prepare_error = 0;
  char here[PATH_MAX];
  if (getcwd(here, sizeof here) == NULL) prepare_error = errno;
  if (!prepare_error && (cwd == NULL || cwd[0] != '/')) {
    int length = snprintf(r->cwd_abs, sizeof r->cwd_abs, "%s/%s", here, cwd == NULL ? "." : cwd);
    if (length < 0 || (size_t)length >= sizeof r->cwd_abs) prepare_error = ENAMETOOLONG;
    cwd = r->cwd_abs;
  }
  /* A relative program is the child's: it starts in `cwd`, so a name there is
   * from `cwd`, not from where this process is. */
  if (!prepare_error && path[0] != '/') {
    int length = snprintf(r->path_abs, sizeof r->path_abs, "%s/%s", cwd, path);
    if (length < 0 || (size_t)length >= sizeof r->path_abs) prepare_error = ENAMETOOLONG;
    path = r->path_abs;
  }
  /* Each path is resolved once here, to a name with no link on it, and
   * the file it reached (or the file a bind's `fd` holds, which a
   * policy's database is) is the one its bind shows: `build_root`
   * (core/sandbox_root.c) opens that name again through no link, mounts
   * from that descriptor, and fails the start (ESTALE) where it is
   * another file. So a program writing beneath a grant while the root
   * is built -- one of the same policy's -- cannot swap a link in on a
   * path's way between this walk and its bind.
   * TODO: `grants_ruleset` (core/sandbox_rules.c) resolves each grant
   * again for its Landlock rule; checking its descriptor against
   * `resolved_ids` would make the rule, the bind and the report one
   * resolution. A swap between the two fails closed meanwhile: the rule
   * is on another file, so Landlock refuses what the bind shows. */
  if (!prepare_error && o->unveil_count > 0) prepare_error = resolve_unveiled(o, r);
  if (!prepare_error && o->unveil_count > 0) prepare_error = host_links(o, r);
  if (!prepare_error && o->unveil_count > 0) prepare_error = settle_names(o, r);
  if (!prepare_error && o->unveiling && !o->proc_only) {
    const char *base = o->root_above != NULL ? o->root_above : getenv("TMPDIR");
    if (base == NULL || base[0] != '/') base = "/tmp";
    int length = snprintf(r->root_dir, sizeof r->root_dir, "%s/cosmic-root-XXXXXX", base);
    if (length < 0 || (size_t)length >= sizeof r->root_dir) prepare_error = ENAMETOOLONG;
    else if (mkdtemp(r->root_dir) == NULL) prepare_error = errno;
    if (prepare_error) r->root_dir[0] = '\0';
    else r->root_fd = open(r->root_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (!prepare_error && r->root_fd < 0) {
      /* TODO: remove one a program moved before this open, which no
       * descriptor names yet, and start on another; waits on a system
       * that makes a directory and opens it in one step. */
      prepare_error = errno;
      rmdir(r->root_dir);
      r->root_dir[0] = '\0';
    }
  }
  *path_given = path;
  *cwd_given = cwd;
  if (prepare_error) free_root(r);
  return prepare_error;
}
#endif

/* Removes the empty directory a root was made at, where there is one, by
 * the name it has now: a program granted the directory above may have
 * moved it. */
void remove_root_dir (struct spawn_root *r) {
  if (r->root_dir[0] == '\0') return;
  (void)cosmic_remove_held(r->root_fd, r->root_dir);
  close(r->root_fd);
  r->root_dir[0] = '\0';
}
