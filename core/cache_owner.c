#define _POSIX_C_SOURCE 200809L

#include "cache_owner.h"

#include <stdio.h>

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
