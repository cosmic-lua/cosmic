#define _POSIX_C_SOURCE 200809L

#include "cache_owner.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "read.h"

enum cosmic_userns cosmic_userns_of_map (const char *map) {
  if (map == NULL) return COSMIC_USERNS_UNKNOWN;
  unsigned long inside, outside, count;
  char extra;
  if (sscanf(map, " %lu %lu %lu %c", &inside, &outside, &count, &extra) != 3)
    return COSMIC_USERNS_YES;
  return (inside == 0 && outside == 0 && count == 4294967295UL)
             ? COSMIC_USERNS_NO
             : COSMIC_USERNS_YES;
}

/* The first namespace's map is one short line; a map cut at the
 * buffer's end is longer than that, so another namespace's either way. */
enum cosmic_userns cosmic_userns_here (void) {
  char map[128];
  return cosmic_userns_of_map(
      cosmic_read_small("/proc/self/uid_map", 0, map, sizeof map) > 0 ? map : NULL);
}

uid_t cosmic_overflow_uid (void) {
  char text[24];
  if (cosmic_read_small("/proc/sys/kernel/overflowuid", 0, text, sizeof text) <= 0 ||
      text[0] < '0' || text[0] > '9')
    return 65534;
  char *line_end = strchr(text, '\n');
  if (line_end != NULL) *line_end = '\0';
  errno = 0;
  char *end = NULL;
  unsigned long value = strtoul(text, &end, 10);
  if (errno != 0 || *end != '\0' || value >= 0xffffffffUL) return 65534;
  return (uid_t)value;
}

/* Linux alone reads a uid_map; Darwin has none. */
#if defined(__linux__)
bool cosmic_overflow_is_system (const char *map, unsigned long overflow) {
  if (map == NULL) return false;
  const char *at = map;
  while (true) {
    while (*at == ' ' || *at == '\t' || *at == '\n') at++;
    if (*at == '\0') return true;
    unsigned long inside, outside, count;
    int used = 0;
    if (sscanf(at, "%lu %lu %lu%n", &inside, &outside, &count, &used) != 3 || used == 0) return false;
    at += used;
    if (*at != '\0' && *at != '\n' && *at != ' ' && *at != '\t') return false;
    if (count > 0 && inside == 0) return false;
    if (overflow >= inside && overflow - inside < count) return false;
  }
}

uid_t cosmic_system_overflow (void) {
  char map[4096];
  ssize_t got = cosmic_read_small("/proc/self/uid_map", 0, map, sizeof map);
  if (got < 0 || (size_t)got == sizeof map - 1) return (uid_t)-1;
  uid_t overflow = cosmic_overflow_uid();
  return cosmic_overflow_is_system(map, overflow) ? overflow : (uid_t)-1;
}
#endif

bool cosmic_cache_roots_entry (uid_t owner, uid_t leaf_owner, uid_t user,
                               uid_t overflow, enum cosmic_userns state) {
  if (owner == 0) return leaf_owner == 0;
  return leaf_owner == user && owner != user && owner == overflow &&
         state != COSMIC_USERNS_NO;
}

bool cosmic_cache_leaf_trusted (uid_t leaf_owner, uid_t user, uid_t overflow,
                                enum cosmic_userns state, bool *foreign) {
  *foreign = false;
  if (leaf_owner == user || leaf_owner == 0) return true;
  if (leaf_owner == overflow && user != overflow &&
      state != COSMIC_USERNS_NO) {
    *foreign = true;
    return true;
  }
  return false;
}
