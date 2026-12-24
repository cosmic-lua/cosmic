/*
 * Private process-startup contract shared by native and portable entries.
 * Portable startup captures and clears the launcher's bounded environment
 * contract before the runtime can create a Lua state. The inherited handles
 * are then adopted into one owned artifact context.
 */

#ifndef COSMIC_STARTUP_H
#define COSMIC_STARTUP_H

#include <stdbool.h>
#include <stdint.h>

#include "lua.h"
#include "portable.h"

/*
 * Private portable launcher environment contract. The entire
 * COSMIC_PORTABLE_ prefix is reserved for the launcher and runtime; callers
 * configure only COSMIC_PORTABLE_CACHE. The launcher first selects two unused
 * descriptors from its bounded candidate set, then leaves the artifact and
 * verified standalone core open on them across its one exec. Startup must
 * validate and clear exactly these bounded fields before Lua can inspect or
 * propagate the environment. cosmic_startup_portable below reads and clears
 * them, cosmic_startup_validate reports a field it found invalid, and
 * cosmic_startup_adopt adopts the handles once validation passes.
 */
#define COSMIC_PORTABLE_ENV_ARTIFACT_FD "COSMIC_PORTABLE_ARTIFACT_FD"
#define COSMIC_PORTABLE_ENV_CORE_FD "COSMIC_PORTABLE_CORE_FD"
/* A `--database` start's database, already open and checked by its parent. */
#define COSMIC_PORTABLE_ENV_DATABASE_FD "COSMIC_PORTABLE_DATABASE_FD"
#define COSMIC_PORTABLE_ENV_TARGET_ID "COSMIC_PORTABLE_TARGET_ID"
#define COSMIC_PORTABLE_ENV_CONFIGURATION_ID "COSMIC_PORTABLE_CONFIGURATION_ID"
#define COSMIC_PORTABLE_ENV_CORE_OFFSET "COSMIC_PORTABLE_CORE_OFFSET"
#define COSMIC_PORTABLE_ENV_CORE_LENGTH "COSMIC_PORTABLE_CORE_LENGTH"
#define COSMIC_PORTABLE_ENV_CORE_SHA256 "COSMIC_PORTABLE_CORE_SHA256"
/* "1" where the launcher hashed the cache entry it hands over, just before
 * it ran it; absent otherwise. */
#define COSMIC_PORTABLE_ENV_CORE_HASHED "COSMIC_PORTABLE_CORE_HASHED"

enum cosmic_startup_kind {
  COSMIC_STARTUP_NATIVE = 1,
  COSMIC_STARTUP_PORTABLE = 2,
  /* A host program: the executable carries its own database. */
  COSMIC_STARTUP_HOST = 3,
  /* A bare core run against a database file of its own: `core --database
   * <path> [program args]`. */
  COSMIC_STARTUP_DATABASE = 4,
};

enum cosmic_startup_test_phase {
  COSMIC_STARTUP_TEST_ARTIFACT_ADOPTED,
  COSMIC_STARTUP_TEST_STARTUP_RELEASED,
  COSMIC_STARTUP_TEST_DATABASE_OPENED,
  COSMIC_STARTUP_TEST_STORE_INSTALLED,
  COSMIC_STARTUP_TEST_MAIN_ENTERING,
  COSMIC_STARTUP_TEST_MAIN_RETURNED,
  COSMIC_STARTUP_TEST_LUA_CLOSED,
  COSMIC_STARTUP_TEST_DATABASE_CLOSED,
  COSMIC_STARTUP_TEST_ARTIFACT_CLOSED,
};

struct cosmic_startup {
  enum cosmic_startup_kind kind;
  const char *artifact_path;
  /* The database a COSMIC_STARTUP_DATABASE start runs against, as named. */
  const char *database_path;
  /* The descriptor of the database a parent handed on, or -1: the start
   * opens `database_path` itself. */
  int database_fd;
  /* Whether artifact_path must name the file artifact_fd holds: set for
   * the joined `--artifact=<path>`, which a `#!` line carries and the
   * kernel may have cut short. */
  bool artifact_path_names_descriptor;
  /* Whether no descriptor was handed on: the artifact is opened by
   * artifact_path and the core is the running executable, so a start into
   * a root of its own holds only what that root shows of them. */
  bool by_path;
  int artifact_fd;
  int core_fd;
  uint32_t launcher_target_id;
  uint32_t launcher_configuration_id;
  uint64_t launcher_core_offset;
  uint64_t launcher_core_length;
  unsigned char launcher_core_sha256[COSMIC_PORTABLE_SHA256_LENGTH];
  /* The launcher hashed the cache entry it hands over
   * (COSMIC_PORTABLE_ENV_CORE_HASHED). */
  bool launcher_hashed;
  const char *contract_error;
};

void cosmic_startup_native (struct cosmic_startup *startup);
/* A native start whose own executable, held open by `fd` at `path`, ends in
 * a host program trailer. */
void cosmic_startup_host (struct cosmic_startup *startup, int fd,
                          const char *path);
/* A native start told to run against the database file at `path`, which
 * may be NULL when the command line named none. */
void cosmic_startup_database (struct cosmic_startup *startup,
                              const char *path);
/* Binds a database start's adopted core to the database it was started
 * with: `path` is the database's absolute path, `recorded` the hex digest
 * its meta records for the core it was written for (NULL when it records
 * none). False, with *error naming why, unless the running core hashes to
 * that digest. */
bool cosmic_database_bind (struct cosmic_artifact *artifact, const char *path,
                           const char *recorded, const char **error);
/* Whether the artifact's selected core range hashes to its manifest digest,
 * checked once and remembered. */
bool cosmic_artifact_core_matches (struct cosmic_artifact *artifact);
void cosmic_startup_portable (struct cosmic_startup *startup,
                              const char *artifact_path);
/* Whether any launcher-private COSMIC_PORTABLE_ name is set. */
bool cosmic_startup_has_private_environment (void);
/* Why `startup` cannot go on -- a portable start that names no artifact,
 * or the contract error its environment left -- or NULL when it can. */
const char *cosmic_startup_validate (const struct cosmic_startup *startup);
/* Adopts the artifact startup chose: false, with *error naming why, when
 * it cannot, and *artifact then holds nothing. */
bool cosmic_startup_adopt (const struct cosmic_startup *startup,
                           struct cosmic_artifact *artifact,
                           const char **error);
/* The linked hook's pause before the runtime starts: false, with *error
 * naming why, when startup must stop instead. */
bool cosmic_startup_test_pause (const struct cosmic_startup *startup,
                                const char **error);
/* The names under the reserved COSMIC_PORTABLE_ prefix the linked hook
 * reads for itself and leaves in place for the processes this one
 * starts, NULL-terminated; the product hook names none, so startup
 * clears every reserved name but COSMIC_PORTABLE_CACHE. */
const char *const *cosmic_startup_test_environment (void);
void cosmic_startup_test_phase (const struct cosmic_startup *startup,
                                enum cosmic_startup_test_phase phase);
/* Runs the main module the build recorded in the database `L`'s store
 * holds, with the command line `argv`: the exit status, and an uncaught
 * error is told on stderr. */
int cosmic_run_main (lua_State *L, int argc, char **argv);
/* The same in parts, for a host that calls the main function in a
 * coroutine and resumes it (core/wasm/entry.c): names the main module and
 * its command line, which stays the caller's until the end, or says why it
 * cannot; calls it, the function a coroutine starts with; and the exit
 * status it came to. */
bool cosmic_prepare_main (lua_State *L, int argc, char **argv);
int cosmic_call_main (lua_State *L);
int cosmic_main_status (void);
int cosmic_runtime_entry (const struct cosmic_startup *startup, int argc,
                          char **argv);

#endif
