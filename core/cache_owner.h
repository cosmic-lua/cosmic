/* Whose a 0555 cache entry may be: the judgement startup makes of the
 * owner of the core it runs from, apart from the system calls that tell it
 * the facts (core/startup.c), so a test holds it with no root, no user
 * namespace and no /proc (core/cache_owner_test.c). */
#ifndef COSMIC_CACHE_OWNER_H
#define COSMIC_CACHE_OWNER_H

#include <stdbool.h>
#include <sys/types.h>

/* Whether this process is in a user namespace other than the first. */
enum cosmic_userns {
  COSMIC_USERNS_NO,
  COSMIC_USERNS_YES,
  /* Its uid_map could not be read: a sandbox that holds /proc from the
   * program (the "system" profile an MCP server runs under) leaves no way
   * to tell. */
  COSMIC_USERNS_UNKNOWN,
};

/* The state `map` says, /proc/self/uid_map's text, or NULL where it could
 * not be read: the first namespace alone maps every id to itself, in one
 * line `0 0 4294967295`. */
enum cosmic_userns cosmic_userns_of_map (const char *map);

/* This process's state, by its /proc/self/uid_map: unknown where it
 * cannot be read, as without /proc. */
enum cosmic_userns cosmic_userns_here (void);

/* The uid a file of a user unmapped in this namespace shows: the kernel's
 * overflowuid, 65534 where the file is missing or does not hold one. */
uid_t cosmic_overflow_uid (void);

/* Whether a 0555 entry owned by `owner` in a leaf owned by `leaf_owner` is
 * root's copy, as `user` sees it: root's, in root's leaf; or, where this
 * user's leaf holds an entry of a root it cannot name (the user's own mount
 * of root's shared directory, or its namespace's, which shows what it does
 * not map as `overflow`), that overflow uid, which is never this user.
 * Only root can put an entry owned by another user in a leaf only its
 * owner and root can write, and root is trusted; and a 0555 entry is hashed
 * on every start, as no stamp is left beside it. So a namespace this
 * process cannot see (COSMIC_USERNS_UNKNOWN) does not refuse it, and a
 * process that can see it is in none does. */
/* Whether a namespace whose uid_map is `map` (NULL where it could not be
 * read) shows the system's files as `overflow`, the overflow uid an unmapped
 * owner reads as: where it maps no root, and not `overflow` itself. A process
 * run as nobody (65534) maps its own uid to 65534, so its own files read as
 * that uid, and so do root's: no file there is the system's by its owner
 * but root's. A line that does not read as three numbers fails it, as does
 * a map that could not be read. */
#if defined(__linux__)
bool cosmic_overflow_is_system (const char *map, unsigned long overflow);

/* The overflow uid where this process's namespace shows the system's
 * files as it ([`cosmic_overflow_is_system`] of its uid_map), or
 * (uid_t)-1: there, where its uid_map cannot be read whole, and where
 * /proc cannot tell. */
uid_t cosmic_system_overflow (void);
#endif

bool cosmic_cache_roots_entry (uid_t owner, uid_t leaf_owner, uid_t user,
                               uid_t overflow, enum cosmic_userns state);

/* Whether the leaf of a cache entry, owned by `leaf_owner`, may hold the
 * entry this core runs from, as `user` sees it. A leaf of this user's or of
 * root's does, as before. A leaf of the overflow uid does too where this
 * process is in a user namespace of its own, or cannot tell (isolate "proc"
 * maps one id, so root's /run/cosmic-sandbox-cores shows as that uid): the
 * leaf may be any unmapped user's, so `*foreign` is set, and the entry is
 * to be hashed on every start and no stamp trusted there. */
bool cosmic_cache_leaf_trusted (uid_t leaf_owner, uid_t user, uid_t overflow,
                                enum cosmic_userns state, bool *foreign);

#endif
