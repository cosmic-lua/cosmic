#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

#include "startup.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "cache_owner.h"
#include "crypto.h"
#include "executable.h"
#include "environment.h"

_Static_assert(COSMIC_PORTABLE_SHA256_LENGTH == COSMIC_SHA256_LENGTH,
               "a manifest names each core by its sha256");


#ifndef COSMIC_TARGET_ID
#error "build.zig must define COSMIC_TARGET_ID"
#endif
#ifndef COSMIC_CONFIGURATION_ID
#error "build.zig must define COSMIC_CONFIGURATION_ID"
#endif

static const char *const portable_environment[] = {
  COSMIC_PORTABLE_ENV_ARTIFACT_FD,
  COSMIC_PORTABLE_ENV_CORE_FD,
  COSMIC_PORTABLE_ENV_TARGET_ID,
  COSMIC_PORTABLE_ENV_CONFIGURATION_ID,
  COSMIC_PORTABLE_ENV_CORE_OFFSET,
  COSMIC_PORTABLE_ENV_CORE_LENGTH,
  COSMIC_PORTABLE_ENV_CORE_SHA256,
};

static bool decimal (const char *text, uint64_t maximum, uint64_t *out) {
  if (text == NULL || *text == '\0') return false;
  uint64_t value = 0;
  size_t digits = 0;
  for (const unsigned char *p = (const unsigned char *)text; *p != 0; p++) {
    if (*p < '0' || *p > '9' || ++digits > 20) return false;
    unsigned digit = *p - '0';
    if (value > (maximum - digit) / 10) return false;
    value = value * 10 + digit;
  }
  *out = value;
  return true;
}

static bool hex_digest (const char *text,
                        unsigned char out[COSMIC_PORTABLE_SHA256_LENGTH]) {
  if (text == NULL) return false;
  for (size_t i = 0; i < COSMIC_PORTABLE_SHA256_LENGTH; i++) {
    unsigned value = 0;
    for (unsigned half = 0; half < 2; half++) {
      unsigned char c = (unsigned char)text[i * 2 + half];
      unsigned digit;
      if (c >= '0' && c <= '9') digit = c - '0';
      else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
      else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
      else return false;
      value = value * 16 + digit;
    }
    out[i] = (unsigned char)value;
  }
  return text[COSMIC_PORTABLE_SHA256_LENGTH * 2] == '\0';
}


static void compiled_startup (struct cosmic_startup *startup,
                              enum cosmic_startup_kind kind,
                              const char *artifact_path) {
  *startup = (struct cosmic_startup){
    .kind = kind,
    .artifact_path = artifact_path,
    .artifact_fd = -1,
    .core_fd = -1,
    .database_fd = -1,
  };
}

bool cosmic_startup_has_private_environment (void) {
  for (size_t i = 0; i < sizeof portable_environment /
                              sizeof portable_environment[0]; i++) {
    if (getenv(portable_environment[i]) != NULL) return true;
  }
  return false;
}

void cosmic_startup_native (struct cosmic_startup *startup) {
  compiled_startup(startup, COSMIC_STARTUP_NATIVE, NULL);
  if (!cosmic_environment_clear_reserved(cosmic_startup_test_environment()))
    startup->contract_error = "reserved portable environment cannot be cleared";
}

void cosmic_startup_host (struct cosmic_startup *startup, int fd,
                          const char *path) {
  cosmic_startup_native(startup);
  startup->kind = COSMIC_STARTUP_HOST;
  startup->artifact_path = path;
  startup->artifact_fd = fd;
}

void cosmic_startup_database (struct cosmic_startup *startup,
                              const char *path) {
  /* Read before the native start clears every COSMIC_PORTABLE_ name. */
  const char *named = getenv(COSMIC_PORTABLE_ENV_DATABASE_FD);
  uint64_t handed = 0;
  bool invalid = named != NULL && (!decimal(named, INT_MAX, &handed) || handed < 3);
  cosmic_startup_native(startup);
  startup->kind = COSMIC_STARTUP_DATABASE;
  startup->database_path = path;
  if (invalid && startup->contract_error == NULL)
    startup->contract_error = "database descriptor field is invalid";
  else if (named != NULL && !invalid)
    startup->database_fd = (int)handed;
}

bool cosmic_artifact_core_matches (struct cosmic_artifact *artifact) {
  if (artifact == NULL || artifact->fd < 0) return false;
  if (artifact->core_checked == 0) {
    const struct cosmic_portable_entry *entry = &artifact->portable.selected;
    /* The descriptor holds the raw core only where the entry is raw. A
     * compressed range hashes to its stored digest, never the core's, and a
     * portable start has already recorded the verdict on the cached core. */
    artifact->core_checked =
        entry->codec == COSMIC_PORTABLE_CODEC_RAW &&
                cosmic_sha256_range_matches(artifact->fd, entry->offset,
                                            entry->length, entry->sha256)
            ? 1
            : -1;
  }
  return artifact->core_checked == 1;
}

void cosmic_startup_portable (struct cosmic_startup *startup,
                              const char *artifact_path) {
  compiled_startup(startup, COSMIC_STARTUP_PORTABLE, artifact_path);

  const char *values[7];
  for (size_t i = 0; i < sizeof values / sizeof values[0]; i++)
    values[i] = getenv(portable_environment[i]);

  /* Neither descriptor named: nothing was handed, and adoption opens the
   * artifact by its path and the core by itself. Naming one alone is no
   * contract. */
  bool by_path = values[0] == NULL && values[1] == NULL;
  const char *hashed = getenv(COSMIC_PORTABLE_ENV_CORE_HASHED);
  uint64_t artifact_fd = 0, core_fd = 0, target, configuration, offset, length;
  if (!by_path && (!decimal(values[0], INT_MAX, &artifact_fd) || artifact_fd < 3))
    startup->contract_error = "portable artifact descriptor field is invalid";
  else if (!by_path && (!decimal(values[1], INT_MAX, &core_fd) || core_fd < 3))
    startup->contract_error = "portable core descriptor field is invalid";
  else if (!by_path && artifact_fd == core_fd)
    startup->contract_error = "portable descriptor fields are equal";
  else if (!decimal(values[2], UINT32_MAX, &target) || target == 0)
    startup->contract_error = "portable launcher target field is invalid";
  else if (!decimal(values[3], UINT32_MAX, &configuration) ||
           configuration == 0)
    startup->contract_error =
        "portable launcher configuration field is invalid";
  else if (!decimal(values[4], UINT64_MAX, &offset))
    startup->contract_error = "portable launcher core offset is invalid";
  else if (!decimal(values[5], UINT64_MAX, &length) || length == 0)
    startup->contract_error = "portable launcher core length is invalid";
  else if (!hex_digest(values[6], startup->launcher_core_sha256))
    startup->contract_error = "portable launcher core digest is invalid";
  else if (hashed != NULL && strcmp(hashed, "1") != 0)
    startup->contract_error = "portable launcher hashed field is invalid";
  /* Only a launcher hashes what it hands over: a start by path, which no
   * launcher made, has nothing the word could be true of. */
  else if (hashed != NULL && by_path)
    startup->contract_error = "portable launcher hashed field names no handed core";
  else {
    startup->launcher_hashed = hashed != NULL;
    startup->by_path = by_path;
    startup->artifact_fd = by_path ? -1 : (int)artifact_fd;
    startup->core_fd = by_path ? -1 : (int)core_fd;
    startup->launcher_target_id = (uint32_t)target;
    startup->launcher_configuration_id = (uint32_t)configuration;
    startup->launcher_core_offset = offset;
    startup->launcher_core_length = length;
  }

  if (!cosmic_environment_clear_reserved(cosmic_startup_test_environment()))
    startup->contract_error = "reserved portable environment cannot be cleared";
}

const char *cosmic_startup_validate (const struct cosmic_startup *startup) {
  if (startup->kind == COSMIC_STARTUP_DATABASE) {
    if (startup->database_path == NULL || startup->database_path[0] == '\0')
      return "--database names no database";
  } else if (startup->kind != COSMIC_STARTUP_NATIVE &&
      (startup->artifact_path == NULL || startup->artifact_path[0] == '\0'))
    return "portable startup names no artifact";
  if (startup->contract_error != NULL) return startup->contract_error;
  return NULL;
}

/* A verified stamp: beside a cache entry named for the selected core, one
 * line of the entry's size, inode, and modification and change seconds --
 * the fields the launcher's stat prints, in its order. Startup writes it
 * after hashing the entry, once a second has passed since the entry last
 * changed, so any later write moves one of the times it records. While it
 * holds, neither the launcher nor startup hashes the entry again. */
static void stamp_line (const struct stat *core_stat, char *line, size_t room) {
  snprintf(line, room, "%llu|%llu|%lld|%lld\n",
           (unsigned long long)core_stat->st_size,
           (unsigned long long)core_stat->st_ino,
           (long long)core_stat->st_mtime, (long long)core_stat->st_ctime);
}

/* The stamp's path and its directory, when the executing core is the cache
 * entry the launcher names for this manifest entry; false for a core run
 * from anywhere else, which is always hashed and never stamped. */
static bool stamp_path (const struct cosmic_portable_entry *entry,
                        const struct stat *core_stat, char *path, size_t room,
                        char *directory, size_t directory_room) {
  char core_path[COSMIC_ARTIFACT_PATH_CAPACITY];
  if (!cosmic_executable_path(core_path, sizeof core_path)) return false;
  char *slash = strrchr(core_path, '/');
  if (slash == NULL || slash == core_path) return false;
  char key[64 + 2 * COSMIC_PORTABLE_SHA256_LENGTH];
  int used = snprintf(key, sizeof key, "core-%u-%u-%llu-",
                      (unsigned)entry->target_id,
                      (unsigned)entry->configuration_id,
                      (unsigned long long)entry->length);
  if (used < 0 || (size_t)used + 2 * COSMIC_PORTABLE_SHA256_LENGTH >= sizeof key)
    return false;
  cosmic_hex(key + used, entry->sha256, COSMIC_PORTABLE_SHA256_LENGTH);
  if (strcmp(slash + 1, key) != 0) return false;
  struct stat path_stat;
  if (lstat(core_path, &path_stat) != 0 ||
      path_stat.st_dev != core_stat->st_dev ||
      path_stat.st_ino != core_stat->st_ino)
    return false;
  *slash = '\0';
  used = snprintf(path, room, "%s/.verified-%s", core_path, key);
  if (used < 0 || (size_t)used >= room) return false;
  used = snprintf(directory, directory_room, "%s", core_path);
  return used >= 0 && (size_t)used < directory_room;
}

static bool stamp_holds (const char *path, const struct stat *core_stat) {
  char expected[96];
  stamp_line(core_stat, expected, sizeof expected);
  int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return false;
  char found[sizeof expected];
  ssize_t length = read(fd, found, sizeof found - 1);
  close(fd);
  if (length <= 0) return false;
  found[length] = '\0';
  return strcmp(found, expected) == 0;
}

/* Best effort: a read-only cache, or an entry changed within this second,
 * is simply hashed again next time. */
static void stamp_write (const char *path, const char *directory,
                         const struct stat *core_stat) {
  time_t now = time(NULL);
  if (now == (time_t)-1 || core_stat->st_ctime >= now ||
      core_stat->st_mtime >= now)
    return;
  char line[96];
  stamp_line(core_stat, line, sizeof line);
  char temporary[COSMIC_ARTIFACT_PATH_CAPACITY + 32];
  int used = snprintf(temporary, sizeof temporary, "%s/.verified.XXXXXX",
                      directory);
  if (used < 0 || (size_t)used >= sizeof temporary) return;
  int fd = mkstemp(temporary);
  if (fd < 0) return;
  size_t length = strlen(line);
  int written = write(fd, line, length) == (ssize_t)length;
  if (close(fd) != 0) written = 0;
  if (!written || rename(temporary, path) != 0) unlink(temporary);
}

/* Refuses the cache entry this core runs from, in the leaf `directory`, for
 * `reason`: removed with its stamp where this user owns the leaf, so the next
 * launch finds none and extracts it again, as the launcher repairs what it
 * sees is wrong. */
static const char *entry_refusal (const char *directory, const char *stamp,
                                  const char *reason) {
  static char why[2 * COSMIC_ARTIFACT_PATH_CAPACITY + 256];
  char core_path[COSMIC_ARTIFACT_PATH_CAPACITY];
  bool named = cosmic_executable_path(core_path, sizeof core_path);
  struct stat leaf;
  bool removed = false;
  if (named && lstat(directory, &leaf) == 0 && leaf.st_uid == geteuid()) {
    removed = unlink(core_path) == 0;
    (void)unlink(stamp);
  }
  snprintf(why, sizeof why, "cache entry %s %s%s",
           named ? core_path : "of this core", reason,
           removed ? "; removed it: run again to extract it" :
                     "; remove it to extract it again");
  return why;
}

/* The first line of the small file `path`, in `text`, or false. */
static bool first_line (const char *path, char *text, size_t room) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return false;
  ssize_t length = read(fd, text, room - 1);
  close(fd);
  if (length <= 0) return false;
  text[length] = '\0';
  char *end = strchr(text, '\n');
  if (end != NULL) *end = '\0';
  return true;
}

/* Whether this process is in a user namespace other than the first, by its
 * uid_map; unknown where a sandbox holds /proc from it. */
static enum cosmic_userns namespaced (void) {
  char map[128];
  return cosmic_userns_of_map(
      first_line("/proc/self/uid_map", map, sizeof map) ? map : NULL);
}

/* The uid a file of a user unmapped in this namespace shows: the kernel's
 * overflowuid, 65534 where the file is missing or does not hold one. */
static uid_t overflow_uid (void) {
  char text[24];
  if (!first_line("/proc/sys/kernel/overflowuid", text, sizeof text) ||
      text[0] < '0' || text[0] > '9')
    return 65534;
  errno = 0;
  char *end = NULL;
  unsigned long value = strtoul(text, &end, 10);
  if (errno != 0 || *end != '\0' || value >= 0xffffffffUL) return 65534;
  return (uid_t)value;
}

/* `*foreign` is set where the leaf is an unmapped user's, accepted only in
 * root's shared cores directory: its entry is hashed every start.
 * Why the cache entry this core runs from, in the leaf `directory`, may not
 * run, or NULL where it may: what a warm launch takes on trust, since its
 * shell sees no mode or length (build/launcher.tl). The leaf is this
 * user's, or root's, and no group or others can write it, so no one else
 * can plant an entry there; the entry is mode 0500 and the manifest's
 * length, as the launcher publishes it, or root's own 0555 (the copies a
 * root caller's sandboxed child runs, `cosmic_cache_roots_entry`).
 * Root's leaf is trusted as root is: a worker that a root run of `cosmic test` starts as a user of its own
 * runs root's cached core. The entry's owner is not judged here: only the
 * leaf's owner can have put it there, and the launcher's warm start runs
 * only a file this user owns. A leaf that fails is refused as the launcher
 * refuses it; an entry that fails is refused by [`entry_refusal`]. */
/* The only place a leaf of an unmapped user is trusted: root's copies of
 * the core (cosmic/child/hold.tl), in /run, which only root writes. */
#define SHARED_CORES_LEAF "/run/cosmic-sandbox-cores"

static const char *cache_refusal (const char *directory, const char *stamp,
                                  const struct stat *core_stat,
                                  uint64_t length, bool *foreign) {
  static char why[2 * COSMIC_ARTIFACT_PATH_CAPACITY + 256];
  struct stat leaf;
  uid_t user = geteuid();
  *foreign = false;
  if (lstat(directory, &leaf) != 0 || !S_ISDIR(leaf.st_mode) ||
      !cosmic_cache_leaf_trusted(leaf.st_uid, user, overflow_uid(),
                                 namespaced(), foreign) ||
      (*foreign && strcmp(directory, SHARED_CORES_LEAF) != 0)) {
    snprintf(why, sizeof why,
             "cache leaf is not a directory this user owns: %s", directory);
    return why;
  }
  if ((leaf.st_mode & (S_IWGRP | S_IWOTH)) != 0) {
    snprintf(why, sizeof why,
             "cache leaf is writable by group or others, mode %o: %s (run "
             "chmod go-w '%s', or name a directory only you control in "
             "COSMIC_PORTABLE_CACHE)",
             (unsigned)(leaf.st_mode & 0777), directory, directory);
    return why;
  }
  /* A 0555 entry of root's is a copy cosmic/child.tl makes in
   * /run/cosmic-sandbox-cores for the user a root caller's child runs as.
   * Under isolate "file" the child sees it in a leaf of its own, owned by
   * a root it cannot name (the overflow uid). Either way only root writes
   * or changes it, and its digest is checked below unless a stamp holds. */
  mode_t mode = core_stat->st_mode & 07777;
  /* A leaf of an unmapped user (root's, under isolate "proc") holds only
   * root's 0555 copy, which is hashed on every start. */
  if (*foreign && !(mode == 0555 && core_stat->st_uid == leaf.st_uid)) {
    char reason[64];
    snprintf(reason, sizeof reason, "is not a mode 0555 copy of the leaf's owner (mode %o)",
             (unsigned)mode);
    return entry_refusal(directory, stamp, reason);
  }
  if (mode != 0500 && !*foreign &&
      !(mode == 0555 &&
        cosmic_cache_roots_entry(core_stat->st_uid, leaf.st_uid, user,
                                 overflow_uid(), namespaced()))) {
    char reason[64];
    snprintf(reason, sizeof reason, "is not mode 0500 (mode %o)",
             (unsigned)mode);
    return entry_refusal(directory, stamp, reason);
  }
  if ((uint64_t)core_stat->st_size != length)
    return entry_refusal(directory, stamp, "length differs from the manifest");
  return NULL;
}

static bool fail_adoption (struct cosmic_artifact *artifact, int core_fd,
                           int physical_fd, const char **error,
                           const char *why) {
  if (physical_fd >= 0) close(physical_fd);
  if (core_fd >= 0) close(core_fd);
  cosmic_artifact_close(artifact);
  if (error != NULL) *error = why;
  return false;
}

bool cosmic_startup_adopt (const struct cosmic_startup *startup,
                           struct cosmic_artifact *artifact,
                           const char **error) {
  cosmic_artifact_init(artifact);
  if (error != NULL) *error = NULL;
  if (startup->kind == COSMIC_STARTUP_NATIVE) return true;
  if (startup->kind == COSMIC_STARTUP_DATABASE) {
    /* The core is the whole of this program's file: the database is not
     * inside it, so there is no manifest, launcher or artifact descriptor
     * to check it against. What the database records of the core is
     * checked once it is open ([`cosmic_database_bind`]). */
    int core_fd = cosmic_executable_fd();
    struct stat core_stat;
    if (core_fd < 0)
      return fail_adoption(artifact, -1, -1, error,
                           "the running core cannot be opened");
    if (fstat(core_fd, &core_stat) != 0 || !S_ISREG(core_stat.st_mode) ||
        core_stat.st_size <= 0)
      return fail_adoption(artifact, core_fd, -1, error,
                           "the running core is not a regular file");
    artifact->fd = core_fd;
    artifact->host = 1;
    artifact->split = 1;
    artifact->device = (uint64_t)core_stat.st_dev;
    artifact->inode = (uint64_t)core_stat.st_ino;
    artifact->file_size = (uint64_t)core_stat.st_size;
    artifact->portable.selected = (struct cosmic_portable_entry){
      .target_id = COSMIC_TARGET_ID,
      .configuration_id = COSMIC_CONFIGURATION_ID,
      .kind = COSMIC_PORTABLE_KIND_CORE,
      .codec = COSMIC_PORTABLE_CODEC_RAW,
      .stored_length = (uint64_t)core_stat.st_size,
      .length = (uint64_t)core_stat.st_size,
    };
    return true;
  }
  if (startup->kind == COSMIC_STARTUP_HOST) {
    /* The kernel executed this very file: there is no launcher's choice to
     * check it against. Its structure is checked here, and its core's digest
     * when something asks for the identity it names. */
    size_t host_length = strlen(startup->artifact_path);
    if (startup->artifact_path[0] != '/' ||
        host_length >= sizeof artifact->logical_path)
      return fail_adoption(artifact, -1, -1, error,
                           "host program path is not absolute, or too long");
    memcpy(artifact->logical_path, startup->artifact_path, host_length + 1);
    artifact->fd = startup->artifact_fd;
    artifact->host = 1;
    struct stat host_stat;
    if (fstat(artifact->fd, &host_stat) != 0 || !S_ISREG(host_stat.st_mode))
      return fail_adoption(artifact, -1, -1, error,
                           "host program is not a regular file");
    artifact->device = (uint64_t)host_stat.st_dev;
    artifact->inode = (uint64_t)host_stat.st_ino;
    artifact->file_size = (uint64_t)host_stat.st_size;
    const char *host_error = NULL;
    if (!cosmic_host_decode(artifact->fd, COSMIC_TARGET_ID,
                            COSMIC_CONFIGURATION_ID, &artifact->portable,
                            &host_error))
      return fail_adoption(artifact, -1, -1, error,
                           host_error == NULL ? "host program is invalid" :
                                                host_error);
    return true;
  }
  int artifact_fd = startup->artifact_fd;
  int core_fd = startup->core_fd;
  if (startup->artifact_path[0] != '/')
    return fail_adoption(artifact, core_fd, -1, error,
                         "portable artifact path is not absolute");
  size_t path_length = strlen(startup->artifact_path);
  if (path_length >= sizeof artifact->logical_path)
    return fail_adoption(artifact, core_fd, -1, error,
                         "portable artifact path is too long");
  memcpy(artifact->logical_path, startup->artifact_path, path_length + 1);
  if (startup->by_path) {
    /* Nothing was handed: this process opens what it runs itself, so each
     * descriptor reaches only what its own root shows of the artifact and the
     * core. */
    artifact_fd = open(startup->artifact_path, O_RDONLY | O_CLOEXEC);
    if (artifact_fd < 0)
      return fail_adoption(artifact, -1, -1, error,
                           "portable artifact path cannot be opened");
    core_fd = cosmic_executable_fd();
    if (core_fd < 0) {
      close(artifact_fd);
      return fail_adoption(artifact, -1, -1, error,
                           "the running core cannot be opened");
    }
  }
  artifact->fd = artifact_fd;

  struct stat artifact_stat;
  if (artifact->fd < 0 || fstat(artifact->fd, &artifact_stat) != 0 ||
      !S_ISREG(artifact_stat.st_mode) || artifact_stat.st_size < 0)
    return fail_adoption(artifact, core_fd, -1, error,
                         "retained artifact descriptor is not a regular file");
  artifact->device = (uint64_t)artifact_stat.st_dev;
  artifact->inode = (uint64_t)artifact_stat.st_ino;
  artifact->file_size = (uint64_t)artifact_stat.st_size;
  /* Only the joined form is held to name its descriptor's file. The
   * two-argument form's path is the launcher's, or the one Proc.relaunch
   * hands on from a parent whose artifact may since have been renamed or
   * replaced, which the retained descriptor exists to survive -- or the
   * name a parent gives the child for it where the child sees the file
   * elsewhere: `cosmic test` names a sandboxed worker's program
   * /tree/o/bin/cosmic (build/test_sandbox.tl's `program_name`). */
  struct stat path_stat;
  if (startup->artifact_path_names_descriptor &&
      (stat(startup->artifact_path, &path_stat) != 0 ||
       path_stat.st_dev != artifact_stat.st_dev ||
       path_stat.st_ino != artifact_stat.st_ino))
    return fail_adoption(artifact, core_fd, -1, error,
                         "portable artifact path does not name the retained "
                         "artifact (a #! line cut short?)");

  const char *decode_error = NULL;
  if (!cosmic_portable_decode(artifact->fd, COSMIC_TARGET_ID,
                              COSMIC_CONFIGURATION_ID,
                              &artifact->portable, &decode_error))
    return fail_adoption(artifact, core_fd, -1, error,
                         decode_error == NULL ? "portable artifact is invalid" :
                                                decode_error);

  const struct cosmic_portable_entry *selected = &artifact->portable.selected;
  if (startup->launcher_target_id != COSMIC_TARGET_ID)
    return fail_adoption(artifact, core_fd, -1, error,
                         "launcher target differs from compiled target");
  if (startup->launcher_configuration_id != COSMIC_CONFIGURATION_ID)
    return fail_adoption(artifact, core_fd, -1, error,
                         "launcher configuration differs from compiled configuration");
  if (selected->target_id != startup->launcher_target_id ||
      selected->configuration_id != startup->launcher_configuration_id)
    return fail_adoption(artifact, core_fd, -1, error,
                         "selected manifest identity differs from launcher");
  if (selected->offset != startup->launcher_core_offset)
    return fail_adoption(artifact, core_fd, -1, error,
                         "selected core offset differs from launcher");
  if (selected->length != startup->launcher_core_length)
    return fail_adoption(artifact, core_fd, -1, error,
                         "selected core length differs from launcher");
  if (memcmp(selected->sha256, startup->launcher_core_sha256,
             COSMIC_PORTABLE_SHA256_LENGTH) != 0)
    return fail_adoption(artifact, core_fd, -1, error,
                         "selected core digest differs from launcher");

  struct stat core_stat;
  if (core_fd < 0 || fstat(core_fd, &core_stat) != 0 ||
      !S_ISREG(core_stat.st_mode) || core_stat.st_size < 0)
    return fail_adoption(artifact, core_fd, -1, error,
                         "retained core descriptor is not a regular file");
  char stamp[COSMIC_ARTIFACT_PATH_CAPACITY + 160];
  char stamp_directory[COSMIC_ARTIFACT_PATH_CAPACITY];
  bool stamped = stamp_path(selected, &core_stat, stamp, sizeof stamp,
                            stamp_directory, sizeof stamp_directory);
  bool foreign_leaf = false;
  if (stamped) {
    const char *refused = cache_refusal(stamp_directory, stamp, &core_stat,
                                        selected->length, &foreign_leaf);
    if (refused != NULL)
      return fail_adoption(artifact, core_fd, -1, error, refused);
  } else if ((uint64_t)core_stat.st_size != selected->length) {
    return fail_adoption(artifact, core_fd, -1, error,
                         "executing core length differs from manifest");
  }
  /* A stamp that holds says the entry was hashed and not written since; a
   * launcher that hashed the entry it hands over says so too. Only a cache
   * entry, in a leaf cache_refusal found no one else can write, is taken on
   * the launcher's word. */
  bool fresh = stamped && !foreign_leaf && stamp_holds(stamp, &core_stat);
  bool hashed = fresh ||
                (stamped && !foreign_leaf && startup->launcher_hashed);
  if (!hashed && !cosmic_sha256_range_matches(core_fd, 0,
                                             selected->length,
                                             selected->sha256)) {
    /* A warm launch leaves a cached core's digest to this one pass, so a
     * cached core damaged with no later time than its stamp's stops here,
     * and is removed so the next launch extracts it again. A core run from
     * anywhere else is named. */
    if (stamped)
      return fail_adoption(artifact, core_fd, -1, error,
                           entry_refusal(stamp_directory, stamp,
                                         "digest differs from the manifest"));
    static char corrupt[COSMIC_ARTIFACT_PATH_CAPACITY + 96];
    char core_path[COSMIC_ARTIFACT_PATH_CAPACITY];
    if (cosmic_executable_path(core_path, sizeof core_path))
      snprintf(corrupt, sizeof corrupt,
               "executing core digest differs from manifest; remove %s "
               "to extract it again", core_path);
    else
      snprintf(corrupt, sizeof corrupt,
               "executing core digest differs from manifest; remove the "
               "cached core to extract it again");
    return fail_adoption(artifact, core_fd, -1, error, corrupt);
  }
  if (stamped && !fresh && !foreign_leaf)
    stamp_write(stamp, stamp_directory, &core_stat);

  int physical_fd = cosmic_executable_fd();
  struct stat physical_stat;
  if (physical_fd < 0 || fstat(physical_fd, &physical_stat) != 0)
    return fail_adoption(artifact, core_fd, physical_fd, error,
                         "physical executable identity is unavailable");
  if (physical_stat.st_dev != core_stat.st_dev ||
      physical_stat.st_ino != core_stat.st_ino)
    return fail_adoption(artifact, core_fd, physical_fd, error,
                         "physical executable differs from retained core");
  close(physical_fd);
  close(core_fd);

  int flags = fcntl(artifact->fd, F_GETFD);
  if (flags < 0 || fcntl(artifact->fd, F_SETFD, flags | FD_CLOEXEC) != 0)
    return fail_adoption(artifact, -1, -1, error,
                         "cannot mark retained artifact close-on-exec");
  artifact->core_checked = 1;
  return true;
}

bool cosmic_database_bind (struct cosmic_artifact *artifact, const char *path,
                           const char *recorded, const char **error) {
  size_t length = strlen(path);
  if (length >= sizeof artifact->logical_path) {
    *error = "the path is too long";
    return false;
  }
  if (recorded == NULL) {
    *error = "it records no core_sha256, so it is not a database written "
             "for a core";
    return false;
  }
  if (!hex_digest(recorded, artifact->portable.selected.sha256)) {
    *error = "it records a core_sha256 that is not a sha256 in hex";
    return false;
  }
  memcpy(artifact->portable.selected.stored_sha256,
         artifact->portable.selected.sha256, COSMIC_PORTABLE_SHA256_LENGTH);
  /* The stamp a portable start leaves beside a cache entry says the
   * entry was hashed and not written since: a core run from that entry,
   * whose name holds the digest the database records, is not hashed again
   * (a checked core is tens of megabytes, and every child of a sealed
   * worker starts so). Any other core is hashed, and stamped if it is an
   * entry. */
  struct stat core_stat;
  char stamp[COSMIC_ARTIFACT_PATH_CAPACITY + 160];
  char stamp_directory[COSMIC_ARTIFACT_PATH_CAPACITY];
  bool stamped = fstat(artifact->fd, &core_stat) == 0 &&
                 stamp_path(&artifact->portable.selected, &core_stat, stamp,
                            sizeof stamp, stamp_directory,
                            sizeof stamp_directory);
  /* A leaf of neither this user nor root (an unmapped user's, as root's
   * is under isolate "proc") is never trusted for a stamp, or written. */
  struct stat leaf_stat;
  bool own_leaf = stamped && lstat(stamp_directory, &leaf_stat) == 0 &&
                  (leaf_stat.st_uid == geteuid() || leaf_stat.st_uid == 0);
  bool fresh = stamped && own_leaf && stamp_holds(stamp, &core_stat);
  if (fresh) artifact->core_checked = 1;
  if (!cosmic_artifact_core_matches(artifact)) {
    *error = "it was written for another core than this one: its "
             "core_sha256 differs from this core's digest";
    return false;
  }
  if (stamped && own_leaf && !fresh)
    stamp_write(stamp, stamp_directory, &core_stat);
  memcpy(artifact->logical_path, path, length + 1);
  return true;
}
