/* What `spawn`'s options ask of a child, and the root its sandbox is made
 * of: what core/spawn.c, core/spawn_options.c (which reads the options)
 * and core/spawn_root.c (which makes the root ready) share. */

#ifndef COSMIC_SPAWN_OPTIONS_H
#define COSMIC_SPAWN_OPTIONS_H

#include <limits.h>
#include <stdbool.h>
#include <sys/types.h>

#include "lauxlib.h"
#include "sandbox.h"

/* How many fields `spawn`'s options have, each at its own stack slot
 * ([`unpack_options`]). */
enum { SPAWN_FIELD_COUNT = 13 };
extern const char *const SPAWN_FIELDS[SPAWN_FIELD_COUNT];

/* What `spawn`'s sandbox (slot 10) and credentials (slot 11)
 * ask, read and checked before anything is made for the child. The
 * strings it points at are those of the tables given, which stay on the
 * stack for the call. */
struct spawn_options {
  int promising;
  unsigned promise_bits;
  /* The socket families the child may make (COSMIC_SOCKETS_ bits). */
  unsigned sockets;
  struct spawn_rlimit rlimits[SPAWN_RLIMIT_MAX];
  int rlimit_count;
  int granting;
  int grant_count;
  /* The grants, in arrays of the room made for them, in Lua userdata the
   * stack slots `grants_anchor` and `unveil_anchor` hold. */
  const char **grant_paths;
  unsigned *grant_letters;
  /* Each grant's target, PATH_MAX bytes a grant: the path of the file its
   * descriptor opened, which `grants_ruleset` writes, or "" for none. */
  char *grant_targets;
  int grants_anchor;
  /* Each unveiled path, the name it is bound at instead of its own or
   * NULL, and what is said of it: `unveil_room` entries of each. */
  int unveiling;
  int unveil_count;
  int unveil_room;
  int unveil_anchor;
  const char **unveiled;
  const char **unveiled_at;
  int *unveiled_writable;
  int *unveiled_noexec;
  int *unveiled_idmap;
  int *unveiled_over;
  int *unveiled_movable;
  /* Each path's descriptor, which the root binds in place of the path
   * resolved again, or -1 (a bind's `fd`). */
  int *unveiled_fd;
  int idmapping;
  int offline;
  int online;
  /* Whether a handed socket the hold cannot govern refuses the start
   * (`setup.whole`). */
  int whole;
  /* The relay's channel, or -1 for none, and its two ports. */
  int relay_channel;
  int relay_ports[2];
  /* The cgroup.procs the child joins its cgroup by, or -1 for none. */
  int cgroup;
#if defined(__APPLE__)
  /* Where the profile's text and its parameters, names and values
   * alternating, are: in the strings of the tables given. */
  const char *seatbelt_profile;
  const char **seatbelt_words;
  int seatbelt_count;
  /* The stack slot that holds `seatbelt_words`, a userdata. */
  int seatbelt_anchor;
  bool seatbelt_boot;
#endif
  int proc_only;
  unsigned long tmp_bytes;
  int tmp_exec;
  /* The directory to make the root's empty directory in, or NULL for
   * TMPDIR. */
  const char *root_above;
  /* The user and group an unveiled child gives root up for. */
  int dropping;
  uid_t drop_uid;
  gid_t drop_gid;
  /* The user and group a child that is not sandboxed runs as. */
  int credentials;
  uid_t credential_user;
  gid_t credential_group;
};

/* core/spawn_options.c. */
bool plain_name (const char *name);
int compare_names (const void *a, const void *b);
void unpack_options (lua_State *L);
int read_sandbox (lua_State *L, struct spawn_options *o);
void read_credentials (lua_State *L, struct spawn_options *o);

/* Where an unveiled or offline child's root is made, and what is put
 * in it: the buffers `struct spawn_plan` points into, which last
 * until the child has started or failed to. */
struct spawn_root {
  /* The directory's name, "" for none, and a descriptor of it, by which it
   * is removed ([`remove_root_dir`]). */
  char root_dir[PATH_MAX];
  int root_fd;
  char *resolved;
  char **resolved_paths;
  struct sandbox_file_id *resolved_ids;
  char **given_names;
  /* The links the root makes, as the host has them (`host_links`):
   * `link_count` places, each with where it leads, in one block of their
   * own (`link_text`), NULL where there are none. */
  char **link_places;
  char **link_targets;
  char *link_text;
  int link_count;
  char path_abs[PATH_MAX];
  char cwd_abs[PATH_MAX];
};

/* core/spawn_root.c. */
void free_root (struct spawn_root *r);
void remove_root_dir (struct spawn_root *r);
#if defined(__linux__)
int mark_unix_binds (const struct spawn_options *o, char *const *resolved_paths, int *marks);
int resolve_root (const char **path_given, const char **cwd_given, struct spawn_options *o,
                  struct spawn_root *r);
#endif

#endif
